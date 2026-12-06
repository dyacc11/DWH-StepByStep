-- ============================================================
-- customerData seeds for scenarios 20-27
-- for_mask = 0 for all rows
-- ============================================================

-- ------------------------------------------------------------
-- Scenario 20 (DLQ): missing / empty key values
-- LOAD_TS_UTC = 20 -> load_id = 8
-- expected: SOURCE_DLQ_ROW in logCustomer, no rows in refCustomer
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (NULL,   'CI00001011', 'Ida',  'Cage',   '2025-01-02', 8, 0),  -- cst_id IS NULL
    (1012,   NULL,         'Ines', 'Castor', '2025-01-02', 8, 0),  -- cst_key IS NULL
    (1013,   '',           'I',    'Clover', '2025-01-02', 8, 0);  -- cst_key = '' (empty)

-- ------------------------------------------------------------
-- Scenario 21 (duplicates): correct rows with duplicate input rows
-- LOAD_TS_UTC = 21 -> load_id = 16
-- expected: 2 SOURCE_DUPLICATE_ROW in logCustomer, 3 rows in refCustomer
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1012, 'CI00001012', 'Ines',   'Castor', '2025-01-02', 16, 0),  -- (AMB) single row
    (1017, 'CI00001017', 'Ines',   'Cedar',  '2025-01-02', 16, 0),  -- (INF) duplicate 1
    (1017, 'CI00001017', 'Ines',   'Cedar',  '2025-01-03', 16, 0),  -- (INF) duplicate 2
    (1018, 'CI00001018', 'Ingrid', 'Callow', '2025-01-03', 16, 0),  -- (DupBk) duplicate 1
    (1018, 'CI00001018', 'Ingrid', 'Callow', '2025-01-03', 16, 0);  -- (DupBk) duplicate 2

-- ------------------------------------------------------------
-- Scenario 22 (AMB): ambiguous dates (invalid)
-- LOAD_TS_UTC = 22 -> load_id = 32
-- expected: ALL_DATES_INVALID / DUPLICATE_MAX_DATE, one row per cst_sk in refCustomer
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1011, 'CI00001011', 'Ida',    'Cage',   '010125',     32, 0),  -- invalid date format
    (1012, 'CI00001012', NULL,     NULL,     NULL,         32, 0),  -- NULL date
    (1012, 'CI00001012', 'Ines',   'Castor', '2025-01-02', 32, 0),  -- correct date
    (1013, 'CI00001013', NULL,     'Clover', NULL,         32, 0),  -- NULL date
    (1013, 'CI00001013', 'I',      'Clover', NULL,         32, 0),  -- NULL date
    (1014, 'CI00001014', NULL,     'Corbin', NULL,         32, 0),  -- NULL date
    (1014, 'CI00001014', 'Ida',    'Corbin', '2025-01-02', 32, 0),  -- duplicate max date
    (1014, 'CI00001014', 'Ira',    'Corbin', '2025-01-02', 32, 0);  -- duplicate max date

-- ------------------------------------------------------------
-- Scenario 23 (AMB fix): corrected ambiguous dates
-- LOAD_TS_UTC = 23 -> load_id = 64
-- expected: refCustomer corrected; 1012 not updated (already OK from scenario 21)
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1011, 'CI00001011', 'Ida',  'Cage',   '2025-01-02', 64, 0),
    (1012, 'CI00001012', 'Ines', 'Castor', '2025-01-02', 64, 0),
    (1013, 'CI00001013', 'I',    'Clover', '2025-01-02', 64, 0),
    (1014, 'CI00001014', 'Ira',  'Corbin', '2025-01-02', 64, 0);

-- ------------------------------------------------------------
-- Scenario 24 (INF): multiple business keys per surrogate key (invalid)
-- LOAD_TS_UTC = 24 -> load_id = 128
-- expected: INFERRED_BUSINESS_KEY in refCustomer
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1015, 'CI00001015', 'Imran', 'C',      '2025-01-02', 128, 0),  -- first key
    (1015, 'CI00001016', 'Imran', 'Curtis', '2025-01-03', 128, 0),  -- second key
    (1017, 'CI00001017', 'Ines',  'Cedar',  '2025-01-02', 128, 0),  -- first key
    (1017, 'CIA0001017', 'Ines',  'Cedar',  '2025-01-02', 128, 0);  -- second key

-- ------------------------------------------------------------
-- Scenario 25 (INF fix): corrected business keys
-- LOAD_TS_UTC = 25 -> load_id = 256
-- expected: refCustomer corrected; 1017 not updated (already OK from scenario 21)
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1015, 'CI00001015', 'Imran', 'C',      '2025-01-02', 256, 0),
    (1015, 'CI00001015', 'Imran', 'Curtis', '2025-01-03', 256, 0),
    (1017, 'CI00001017', 'Ines',  'Cedar',  '2025-01-02', 256, 0),
    (1017, 'CI00001017', 'Ines',  'Cedar',  '2025-01-03', 256, 0);

-- ------------------------------------------------------------
-- Scenario 26 (DupBk): multiple surrogate keys per business key (invalid)
-- LOAD_TS_UTC = 26 -> load_id = 512
-- expected: DUPLICATE_BUSINESS_KEY in refCustomer
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1018, 'CI00001018', 'Ingrid', 'C',      '2025-01-02', 512, 0),  -- business key 1
    (1019, 'CI00001018', 'Ingrid', 'Callow', '2025-01-03', 512, 0),  -- business key 1 (duplicate)
    (1020, 'CI00001020', 'Ivor',   'C',      '2025-01-02', 512, 0),  -- business key 2
    (1021, 'CI00001020', 'Ivor',   'Crosby', '2025-01-03', 512, 0);  -- business key 2 (duplicate)

-- ------------------------------------------------------------
-- Scenario 27 (DupBk fix): corrected business keys
-- LOAD_TS_UTC = 27 -> load_id = 1024
-- expected: refCustomer corrected; extra surrogate keys remain (orphans)
-- ------------------------------------------------------------
INSERT INTO customerData
    (cst_id, cst_key, cst_firstname, cst_lastname, cst_create_date, load_id, for_mask)
VALUES
    (1018, 'CI00001018', 'Ingrid', 'C',      '2025-01-02', 1024, 0),
    (1018, 'CI00001018', 'Ingrid', 'Callow', '2025-01-03', 1024, 0),
    (1020, 'CI00001020', 'Ivor',   'C',      '2025-01-02', 1024, 0),
    (1020, 'CI00001020', 'Ivor',   'Crosby', '2025-01-03', 1024, 0);


-- ============================================================
-- simTestLoadScenario: customer invalid test scenarios 20-30
-- tls_Product_load_id = 0, tls_Sales_load_id = 0 (customer only)
-- ============================================================

INSERT INTO simTestLoadScenario
    (tls_id, tls_name, tls_description, tls_Customer_load_id, tls_Product_load_id, tls_Sales_load_id)
VALUES
    -- --------------------------------------------------------
    -- Single scenarios (20-27): one block each
    -- --------------------------------------------------------
    (20, 'C-IC20', 'Customer invalid: Missing key values',
         8,    0, 0),
    (21, 'C-IC21', 'Customer invalid: Duplicate correct rows',
         16,   0, 0),
    (22, 'C-IC22', 'Customer invalid: Ambiguous dates',
         32,   0, 0),
    (23, 'C-IC23', 'Customer invalid: Ambiguous dates, corrected data',
         64,   0, 0),
    (24, 'C-IC24', 'Customer invalid: Inferred members',
         128,  0, 0),
    (25, 'C-IC25', 'Customer invalid: Inferred members, corrected data',
         256,  0, 0),
    (26, 'C-IC26', 'Customer invalid: Duplicate business keys',
         512,  0, 0),
    (27, 'C-IC27', 'Customer invalid: Duplicate business keys, corrected data',
         1024, 0, 0),

    -- --------------------------------------------------------
    -- Combined scenarios (28-30): bitmask combinations of blocks
    -- 28 = 8 + 16                    (DLQ + duplicates)
    -- 29 = 32 + 128 + 512            (AMB + INF + DupBk, invalid)
    -- 30 = 64 + 256 + 1024           (AMB + INF + DupBk, corrected)
    -- --------------------------------------------------------
    (28, 'C-IC28', 'Customer invalid: Combined: DLQ + duplicates (preload)',
         24,   0, 0),
    (29, 'C-IC29', 'Customer invalid: Combined: ambiguous dates + inferred + duplicate business keys',
         672,  0, 0),
    (30, 'C-IC30', 'Customer invalid: Combined: corrected ambiguous dates + inferred + duplicate business keys',
         1344, 0, 0);

