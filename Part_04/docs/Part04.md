![Article Logo](../img/part4_title.png)
# Making a Simple Pipeline Robust, Part 1

<p align="right">
<i>"Be liberal in what you accept, and conservative in what you send."</i>
<br>Jonathan Bruce Postel
</p>

In the previous part, we deliberately assumed that the pipeline processes only valid data. This was done to first describe the baseline logic. However, if the data turns out to be invalid, the pipeline does not guarantee its correct transformation into the "gold" zone. Let's explore how data can be corrupted and what to do in such cases.

Last time, we started with the "Product" dimension, as its pipeline was the simplest. When it comes to handling invalid data, it is easiest to start with the "Customer" dimension, since it lacks SCD Type 2 validity ranges that could also contain errors.

### The "Customer" Dimension and Choosing an Approach to Handle Invalid Data

Let's review the dimension fields and add some notes:

| Field | Notes |
| --- | --- |
| **cst_id** | used in facts |
| **cst_key** | business key, used for identification |
| cst_firstname | may be initially empty |
| cst_lastname | may be initially empty |
| *cst_create_date* | used to determine the last modification |

The first field, highlighted in bold and serving as the surrogate key, `cst_id`, is transformed via `cst_sk` into `Customer_Key` and used for joining with the fact table.

Such a field cannot be `NULL`; otherwise, it becomes unusable. A customer with `cst_id=NULL` cannot have any purchases, making business analysis impossible. Therefore, if this field is `NULL`, it is an invalid record caused by a flaw in the CRM system's logic. Allowing a `NULL` value in the surrogate key into the `REF` zone will make such a record unusable for joining with facts; moreover, since the `NOT NULL` constraint is not applied to this field, the pipeline will not fail with an error, and the invalid record will silently end up in `REF`.

Therefore, such records must not be allowed into the `REF` zone. We could silently filter them out, but this approach would hide flaws in the CRM system's logic, whose data we copy "as is" into the `RAW` zone, and the team responsible for it would remain unaware that they are sending invalid data.

The best solution is to filter out such records and store them in a separate zone. In this case, after the pipeline runs, we can generate a report on the invalid data and send it to the CRM team for remediation.

This approach is called a DLQ (Dead Letter Queue). In general, there are two main ways to prevent the pipeline from aborting when invalid data is present at the input:

* Controlled pipeline stop. In this scenario, the presence of invalid data at the input is detected, and the pipeline is forcibly stopped. This ensures data integrity in the `REF` zone.
* The DLQ approach: invalid data is filtered out, and only valid data proceeds to processing.

For relational databases and pipelines implemented as simple SQL scripts, it is also possible to wrap all operations in a transaction. Then, in the event of data integrity errors, the entire transaction will be rolled back, and the invalid data will not reach the `REF` zone. However, this is essentially equivalent to a controlled pipeline stop, as no data will reach the `REF` zone. Such an approach (easily implemented in relational RDBMSs) scales poorly on a compute cluster for parallel processing. If we plan to expand our solution to more complex storage systems and big data in the future, we should adopt an approach that can be scaled from the start.

SQLite lacks a built-in mechanism for gracefully stopping script execution (outside of triggers), even if we know in advance that an error will occur. Therefore, it makes more sense to adhere to the DLQ strategy from the start, which is exactly what we will implement.

To save an invalid record with `cst_id=NULL` and subsequently notify the CRM team, we need to create a separate table:

```SQL
DROP TABLE IF EXISTS dlqCustomer;

CREATE TABLE dlqCustomer (
    cst_id           INTEGER,
    cst_key          TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_create_date  TEXT,

-- ** storing the history  **
    LOAD_TS_UTC      INTEGER,  -- load timestamp (UTC)
    RECORD_SOURCE    TEXT      -- source
);
```

Structurally, it is similar to `rawCustomer`, and records with `cst_id=NULL` will be copied into it. These same records will be excluded from processing for `refCustomer`.
It makes sense to also consider what other types of records would violate the integrity of `refCustomer`. Since our model allows empty first and last names, we need a field that uniquely identifies the customer for business analysis. This field will be the business key `cst_key`, and it cannot be missing.
If the surrogate key cannot be missing for joining with facts, then the business key cannot be missing for business analysis, given the freedom of allowed values for the other fields. The absence of the `cst_create_date` field is not a strict requirement and will be considered separately.
Thus, we derive the following set of rules for moving data to the `dlqCustomer` table and excluding it from further processing for the `REF` zone:

* Either the `cst_id` field is `NULL`.
* Or the `cst_key` field is `NULL`.
* Or the `cst_key` field is an empty string after trimming leading and trailing whitespace.

This logic can be represented by the following diagram:

```mermaid
flowchart LR
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   treat["Process to refCustomer"]
   ref("refCustomer")
   dlq("dlqCustomer")
 end

 raw --> checkDLQ
 checkDLQ -->|No|treat
 checkDLQ -->|Yes|dlq
 treat --> ref

classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;

class checkDLQ cRose
class dlq cGreyYellow
class raw cBronze
class Silver cSilver
class ref lightGreen
class treat lightBlue
```

The following code is responsible for populating the `dlqCustomer` table:

```SQL
INSERT INTO dlqCustomer
SELECT rc.*
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
WHERE 
 rc.cst_id IS NULL OR 
 rc.cst_key IS NULL OR
 TRIM(rc.cst_key) = ''
```
As in the previous case, we use the wildcard `*` here to shorten the code in the article, but in the repository code, the fields are listed explicitly.
What exactly caused the data to be moved to the "quarantine" table `dlqCustomer` (for example, specifically `cst_id`) could be made into a separate field, but this would complicate the code. For the convenience of building monitoring dashboards, such an additional field can be provided in the future.

For the `Process to refCustomer` pipeline, the filter will be the inverse:

```SQL
-- some code
WHERE 
(
 rc.cst_id IS NOT NULL AND
 rc.cst_key IS NOT NULL AND
 TRIM(rc.cst_key) <> ''
)
-- some code
```

However, we will not present the code for `Process to refCustomer` just yet, as we have not yet considered all cases of invalid data.

### Invalid Dates

It would be no exaggeration to say that date processing is one of the most tedious tasks in programming.
In our case, we can readily list at least three scenarios where the simple pipeline described earlier will need to be fixed:

* Incorrect data format. We expect the `2025-02-10` format, but the data contains `02102025` or `050225`.
* Empty date, such as `NULL` or an empty string, which the previous version of the pipeline cannot process.
* Duplicates with identical dates.

Let's examine these cases with specific examples. To do this, we will create several such records using numbers starting from `1011` with the prefix `CI`, which stands for `Case Invalid`, meaning invalid test data. For the first and last names, we will also use data starting with `C` for the last name and `I` for the first name. For `LOAD_TS_UTC`, we will start numbering from 20.

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1011 | CI00001011 | Ida           | Cage         | 010125          |   20        |
|   1012 | CI00001012 | *NULL*        | *NULL*       | *NULL*          |   20        |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   20        |
|   1013 | CI00001013 | *NULL*        | Clover       | *NULL*          |   20        |
|   1013 | CI00001013 | I             | Clover       | *NULL*          |   20        |
|   1014 | CI00001014 | *NULL*        | Corbin       | *NULL*          |   20        |
|   1014 | CI00001014 | Ida           | Corbin       | 2025-01-02      |   20        |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02      |   20        |

We will fix the `simCurrentLoadScenario` table and the data later, once we verify the algorithm. For now, `LOAD_TS_UTC=20` is used as a placeholder.

As you can see:

* For the first record with `cst_id=1011`, there is a date in a different format.
* For the records with `cst_id=1012`, one date is `NULL` and the second is valid.
* For the records with `cst_id=1013`, both dates are `NULL`.
* For the records with `cst_id=1014`, one date is `NULL` and two have `2025-01-02`.

Let's analyze these cases one by one.
The first case is an incorrect date format. We will replace such a value with a minimum placeholder date, for example, `1900-01-01`. Indeed, guessing the required format from the available data is a complex task. Such an approach can be found in migration tools, where it is justified because it is performed only once. In a regular pipeline, there is no point in trying to figure out the format on the fly: it is better to insert a placeholder date and notify the data source about the invalidity, so that when valid data for the same user is provided next time, it can be corrected in the DWH.

For SQLite, it is convenient to use the `date(x)` function, which either returns `NULL` if conversion is impossible, or normalizes the string so that the result does not match the input. For example, for the argument `010125`, it will return `-4685-08-15`, which does not match the argument value. And for the argument `01-01-2025`, it will return `NULL`.

The logic of this check can be seen in the following test query:

```SQL
SELECT 
  column1,
  date(column1) AS directConvert, 
  CASE 
     WHEN  column1 IS NULL
        THEN  '1900-01-01'
     WHEN date(TRIM(column1)) IS NULL 
        OR date(TRIM(column1)) <> TRIM(column1)
        THEN  '1900-01-01'
     ELSE date(TRIM(column1)) 
  END AS newDate
FROM (
  VALUES ( '2025-10-02' ),
  ( '010125' ),
  ( '01-01-2025' ),
  ( '  2025-10-05  '),
  ( NULL )
) AS t;
```

This query returns the following table:

| column1          | directConvert | newDate    |
| ---------------- | ------------- | ---------- |
| 2025-10-02       | 2025-10-02    | 2025-10-02 |
| 010125           | -4685-08-15   | 1900-01-01 |
| 01-01-2025       |               | 1900-01-01 |
| '  2025-10-05  ' | *NULL*        | 2025-10-05 |
| *NULL*           | *NULL*        | 1900-01-01 |

A date with surrounding whitespace characters `'  2025-10-05  '` is converted to `NULL` by direct conversion, so the whitespace characters must be trimmed.
Therefore, the previously introduced transformation zone algorithm used in the pipeline for `refCustomer` needs to be changed:

```SQL
WITH tfmCustomer AS
(
 SELECT 
    rc.cst_id AS cst_sk,
    TRIM(rc.cst_key) AS cst_code,
    TRIM( COALESCE(rc.cst_firstname,'') ) AS cst_firstname,
    TRIM( COALESCE(rc.cst_lastname,'') ) AS cst_lastname,
    CASE
      WHEN rc.cst_create_date IS NULL
        THEN  '1900-01-01'
      WHEN date(TRIM(rc.cst_create_date)) IS NULL
        OR date(TRIM(rc.cst_create_date)) <> TRIM(rc.cst_create_date)
        THEN  '1900-01-01'
     ELSE date(TRIM(rc.cst_create_date))
    END AS cst_updated_date,
    TRIM(rc.cst_create_date) AS cst_create_date,
    rc.LOAD_TS_UTC,
    rc.RECORD_SOURCE
 FROM rawCustomer AS rc
 INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
 WHERE
 (
   rc.cst_id IS NOT NULL AND
   rc.cst_key IS NOT NULL AND
   TRIM(rc.cst_key) <> ''
 )
)
```

In this case, we use it for the `cst_updated_date` field, which is used further in `refCustomer`, but we keep the original value without surrounding whitespace characters so that we can notify the source that the date was invalid and its value was changed. The calculation of the `date_idx` field using `ROW_NUMBER()` to select records with the maximum date from a group by surrogate key will now have to be moved to the next `RNK` (rank zone) as a CTE:

```SQL
...
, rnkCustomer AS
(
 SELECT 
    cst_sk,
    cst_code,
    cst_firstname,
    cst_lastname,
    cst_updated_date,
    ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC ) AS date_idx,
    LOAD_TS_UTC,
    RECORD_SOURCE
  FROM tfmCustomer
)
```

Such an algorithm will allow correctly processing both the record with `cst_id=1011` and the record with `cst_id=1012`. In the second case, the actual date will be selected from the set of the placeholder date `'1900-01-01'` and the actual date.

However, this algorithm will not allow correctly processing the records with `cst_id=1013` or `cst_id=1014`, because there are two identical dates there. Moreover, the data itself does not give us unambiguous information to choose one date or another as the last modification date. For example, in the case of `cst_id=1014`, which exact name, `'Ida'` or `'Ira'`, should be chosen as the last one?

The solution in this case is to use a special technical database field for selection and mark the selected record for the `REF` zone as ambiguous. At the same time, all records that led to the ambiguity must be provided to the CRM source developers. For ambiguous records, it makes sense to create a separate `AMB` zone, but implementing it as a CTE is not beneficial, as we would compute a similar algorithm twice: both for notifying the developers and for use in the pipeline to populate the `REF` zone data. It makes sense to materialize such a zone in a separate table `intCustomerAmb`, where the prefix `int` means "internal". Additional fields can also be added to such a table for calculation convenience and a field for the reason of placing it in this zone.

The concept of the `AMB` zone can be explained by the following diagram:

```mermaid
block-beta
  columns 5

  c11["RAW"]
    c12["Ok data"] c13["AMB data 1"] 
     c14["AMB data 2"] c15["DLQ data"]
   space:5

  c21["DLQ"]
    c22[" "]
     c23[" "] c24[" "]
      c25["DLQ data"] 
   space:5

  c31["AMB"]
    c32[" "] c33[" "]
     c34["AMB data 2"] c35[" "]
   space:5

  c41["STG"]
    c42["Ok data"] c43[" "]
     c44[" "] c45[" "]
  space:5

  c51["REF"]
    c52["Ok data"] c53[" "]
     c54["AMB data 2"] c55[" "]

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef red2 fill:#e87164;
classDef cWhite fill:none, stroke:#000000;
classDef cTransparent fill:none, stroke:none;
classDef dashed stroke-dasharray:5 5;

c12 --> c42
c42 --> c52
c14 --> c34
c34 --> c54
c15 --> c25

class c11,c21,c31,c41,c51 lightBlue
class c22,c23,c24,c32,c35,c33,c45,c53,c55 cTransparent
class c15,c25 red2
class c12,c42,c52 lightGreen
class c13,c14,c34,c54 cGreyYellow 
class c43,c44 cWhite 
class c43,c44 dashed 
```

Let's assume that at the `RAW` level, the data consists of the following parts:

* "Ok data" - valid data.
* "AMB data 1" - ambiguous dates, the first of two options.
* "AMB data 2" - ambiguous dates, the second of two options.
* "DLQ data" - invalid data without a key.

Then the "DLQ data" is moved to "quarantine", the `DLQ` zone, and excluded from further processing. From the ambiguous data, the latest version "AMB data 2" is selected by the technical parameter `rowid` and placed in the `AMB` zone. This allows excluding both "AMB data 1" and "AMB data 2" from the `STG` zone, so that only valid data remains there, which is then inserted into the `REF` zone via the `UPSERT` operation. At the same time, data from the `AMB` zone is also placed into the `REF` zone, but only if it is not already there. In addition, they are marked as ambiguous. This allows them to be filtered out at the "gold" zone level.

Placing data from the `AMB` zone into the `REF` zone is intended to prevent orphaned relationships in the fact table, that is, when a fact exists but the related dimension is missing due to its ambiguity.

A more detailed diagram looks like this:

```mermaid
flowchart TD
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   dlq("dlqCustomer")
   subgraph tfmProcess["rawCustomer to tfmCustomer"]
     field_rn["Rename fields"]
     field_fmt["Fields formatting"]
     cur_flt["Current load filter"]
     cur_flt --> field_fmt --> field_rn
   end

   subgraph ambProcess["rnkCustomer to intCustomerAmb"]
     flt_amb["Filter ambiguous"]
     mrk_ambUniq["Mark unique"]
     flt_amb -.- mrk_ambUniq
   end
   subgraph rnkCalc["tfmCustomer to rnkCustomer"]
     calc_rnk["Calc ranks"]
   end
   subgraph bfStg["rnkCustomer to stgCustomer"]
      excl_amb["Exclude AMB"]
      sel_last["Last Date"]
      excl_amb --> sel_last
   end
   ambToRef["INSERT\nIF NOT EXISTS"]
   tfmTrans("tfmCustomer\n(Transform Zone)")
   rnk("rnkCustomer\n(Rank Zone)")
   amb("intCustomerAmb\n(AMB Zone)") 
   stg("stgCustomer\n(Staging Zone)") 
   treat["UPSERT"]
   ref("refCustomer")
 end

 raw --> checkDLQ
 checkDLQ -->|No|tfmProcess
 checkDLQ -->|Yes|dlq

 tfmProcess --> tfmTrans
 rnk --> ambProcess

 tfmTrans --> rnkCalc
 rnkCalc --> rnk
 rnk --> bfStg 
 ambProcess  --> amb
 amb -->|Exclude| bfStg
 amb --> ambToRef
 ambToRef -->|"(2)"| ref
 bfStg  --> stg
 stg --> treat  
 treat -->|"(1)"|ref

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef cGreyBlue fill:#9ad6d5,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef dashed stroke-dasharray:5 5;
classDef yell2 fill:#d8b569;
classDef red2 fill:#e87164;
classDef blueGreen fill:#ADD8E6;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;

class raw cBronze;
class Silver cSilver;
class ref lightGreen;
class treat,tfmProcess,ambProcess,bfStg,rnkCalc,ambToRef lightBlue;
class stg lightViolet;
class stg dashed;
class field_rn,field_fmt,cur_flt,calc_rnk,sel_last lightYellow;
class flt_amb,mrk_ambUniq,excl_amb lightYellow;
class tfmTrans cGreyBlue;
class checkDLQ cRose;
class dlq red2;
class amb cGreyYellow;
class rnk blueGreen;
class tfmTrans,rnk dashed;
```

In the `RNK` zone, where ranks are calculated, we can prepare data for both the `STG` and `AMB` zones. This calculation requires minimal resources when the number of duplicates is low, but allows for code reuse later on.

As you can see, in `rnkCustomer to stgCustomer` we exclude `AMB` zone data from the `RNK` dataset and then determine the latest date. The `UPSERT` operation from the `STG` zone is performed first, followed by the `INSERT` operation from the `AMB` zone.

Let's modify the `tfmCustomer` code and add an extra `src_rowid` field for the row number in `RAW`:

```SQL
...
WITH tfmCustomer AS
(
 SELECT 
    rc.cst_id AS cst_sk,
    TRIM(rc.cst_key) AS cst_code,
    TRIM( COALESCE(rc.cst_firstname,'') ) AS cst_firstname,
    TRIM( COALESCE(rc.cst_lastname,'') ) AS cst_lastname,
    CASE
      WHEN rc.cst_create_date IS NULL
        THEN  '1900-01-01'
      WHEN date(TRIM(rc.cst_create_date)) IS NULL
        OR date(TRIM(rc.cst_create_date)) <> TRIM(rc.cst_create_date)
        THEN  '1900-01-01'
     ELSE date(TRIM(rc.cst_create_date))
    END AS cst_updated_date,
    TRIM(rc.cst_create_date) AS cst_create_date,
    rc.rowid AS src_rowid,
    rc.LOAD_TS_UTC,
    rc.RECORD_SOURCE
 FROM rawCustomer AS rc
 INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
 WHERE
 (
   rc.cst_id IS NOT NULL AND
   rc.cst_key IS NOT NULL AND
   TRIM(rc.cst_key) <> ''
 )
)
```

Now we can implement a universal `rnkCustomer`:

```SQL
...
, rnkCustomer AS
(
 SELECT 
    cst_sk,
    cst_code,
    cst_firstname,
    cst_lastname,
    cst_updated_date,
    ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC ) AS date_idx,
    ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC, src_rowid DESC ) AS rn,
    COUNT(*) OVER (PARTITION BY cst_sk, cst_updated_date) AS same_dt_cnt,
    MAX(CASE WHEN cst_updated_date <> '1900-01-01' THEN 1 ELSE 0 END) OVER (PARTITION BY cst_sk) AS has_real_dt,
    LOAD_TS_UTC,
    RECORD_SOURCE
  FROM tfmCustomer
)
```

The `date_idx` field will be used in the `STG` zone, where the data is already valid, while the `rn`, `same_dt_cnt`, and `has_real_dt` fields will be used in the `AMB` zone to identify ambiguities.

Now let's create a table for ambiguities:

```SQL
DROP TABLE IF EXISTS intCustomerAmb;

CREATE TABLE intCustomerAmb (
    cst_sk           INTEGER,
    cst_code         TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
-- ** reason to be in table: 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE'
    cst_status       TEXT
);
```

The table is almost identical to the `tfmCustomer` CTE, with the exception that the original `cst_create_date` is omitted and a `cst_status` field is added to indicate the reason a record was placed in this zone:

* `ALL_DATES_INVALID`: all dates are invalid. This status is also used for duplicates where all dates are invalid.
* `DUPLICATE_MAX_DATE`: duplicates with the same maximum date, making it impossible to select a single record.

The implementation for `AMB`, which must be executed first, looks like this:

```SQL
DELETE FROM intCustomerAmb;

WITH tfmCustomer AS
  -- see above
)
, rnkCustomer AS (
 -- see above
)
,amb AS (  -- temporary zone
    SELECT *,
        CASE
            WHEN has_real_dt = 0 THEN 'ALL_DATES_INVALID'
            WHEN cst_updated_date <> '1900-01-01' AND same_dt_cnt > 1 THEN 'DUPLICATE_MAX_DATE'
            ELSE 'OK'
        END AS cst_status
    FROM rnkCustomer
)
INSERT INTO intCustomerAmb (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
FROM amb
WHERE cst_status <> 'OK' AND rn = 1;
```

**Important:** the `intCustomerAmb` table is cleared before being populated in the pipeline. Only the single selected record for duplicates is inserted into it (`rn = 1`). A separate table for preserving history for developers will be created and described later.

We calculate the status based on the following fields:

* `has_real_dt`: if the maximum date in the `cst_sk` group is the placeholder date, this field has a value of `0`.
* `same_dt_cnt`: the number of rows with the same date for a given `cst_sk`.

In other words, if all dates in a group are placeholders, the status is 'ALL_DATES_INVALID'. If there are at least two identical maximum dates in the group, the status is 'DUPLICATE_MAX_DATE'.

The `rn` field in `rnkCustomer` differs from `date_idx` by including an additional sorting column, which allows us to uniquely identify a row (a tie-breaker) among duplicates. It is used to select the single record to be inserted into `intCustomerAmb`. Having just one row from the duplicates is enough to exclude all ambiguities from `stgCustomer` for a given `cst_sk`.

Since we are introducing a new `cst_status` field, it must also be included in `refCustomer`:

```SQL
DROP TABLE IF EXISTS refCustomer;

CREATE TABLE refCustomer (
    cst_sk           INTEGER,
    cst_code         TEXT,
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    
-- ** storing the history  **
    LOAD_TS_UTC      INTEGER,  -- load timestamp (UTC)
    RECORD_SOURCE    TEXT,      -- source
-- ** column difference  **    
    HDIFF            TEXT,
-- ** status of the record: 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE' | 'OK'
    cst_status       TEXT
);

-- create the unique index for the key column
CREATE UNIQUE INDEX UQ_refCustomer_cst_sk ON refCustomer(cst_sk);
```

The insert from `stgCustomer` is modified to account for the records that need to be excluded:

```SQL
WITH tfmCustomer AS
  -- see above
)
, rnkCustomer AS (
 -- see above
)
,stgCustomer AS
(
 SELECT 
   cst_sk,
   cst_code,
   cst_firstname,
   cst_lastname,
   cst_updated_date,
   LOAD_TS_UTC,
   RECORD_SOURCE,
   concat_ws('|',cst_firstname,cst_lastname,cst_updated_date,'OK') AS HDIFF,
   'OK' AS cst_status
FROM rnkCustomer
WHERE date_idx = 1
AND NOT EXISTS (SELECT 1 FROM intCustomerAmb a WHERE a.cst_sk = rnkCustomer.cst_sk)
)
INSERT INTO refCustomer
SELECT *
FROM stgCustomer
WHERE true
ON CONFLICT(cst_sk) DO UPDATE 
SET
    cst_code  = excluded.cst_code,
    cst_firstname  = excluded.cst_firstname,
    cst_lastname  = excluded.cst_lastname,
    cst_updated_date  = excluded.cst_updated_date,
    LOAD_TS_UTC  = excluded.LOAD_TS_UTC,
    RECORD_SOURCE  = excluded.RECORD_SOURCE,
    HDIFF = excluded.HDIFF,
    cst_status = excluded.cst_status
WHERE refCustomer.HDIFF IS NOT excluded.HDIFF;
```

The `cst_status` field is now included in `HDIFF` to track changes. For example, if we have ambiguous records with the same date, and later we keep only one of them in the input `CSV` file to resolve the ambiguity, that record will no longer end up in `intCustomerAmb` on the next run. For such a record, only the status has changed and needs to be updated, which is why we include it in `HDIFF`.

After processing the valid data, we insert the ambiguous records for `cst_sk` values that are not yet in `refCustomer`:

```SQL
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    concat_ws('|',cst_firstname,cst_lastname,cst_updated_date,cst_status) AS HDIFF,
    cst_status
FROM intCustomerAmb
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;
```

Since this insert is intended solely to prevent orphaned dimensions in the fact table, no updates are performed. Therefore, a change in status to invalid, as well as a change in the `HDIFF` value, will not trigger a data update in `refCustomer`.

Given that the `intCustomerAmb` table is cleared every time the pipeline runs, a separate `logCustomer` table is intended for persistent storage of invalid data for CRM developers:

```SQL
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
-- ** status of the record: 'ALL_DATES_INVALID' | 'DUPLICATE_MAX_DATE' | 'OK'
    cst_status       TEXT
);
```

Original records from `rawCustomer` with the calculated status are inserted into this table:

```SQL
INSERT INTO logCustomer
SELECT 
    rc.*,
    amb.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
  ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerAmb AS amb
  ON rc.cst_id = amb.cst_sk
```

We select only those surrogate keys that have ambiguities and insert the full set of records associated with them creating the conflict. The selection is performed only for the current `LOAD_TS_UTC`. The `rc.*` wildcard is used only to shorten the code example in the article. The `cst_sk` field is derived from `cst_id` in `tfmCustomer`.

It is important to understand that `logCustomer` is intended exclusively for invalid records, so it does not copy the entire `RAW`, which includes valid records as well.
This table is not shown in the diagram above, as it only describes the population of `refCustomer`.

To debug this part of the pipeline, we can use the data table at the beginning of the section. We insert the data from it directly into `rawCustomer`, since we have not yet covered all invalid cases. The source (`RECORD_SOURCE`) is set to 'CRM'. For the queries to work, we also need to set the current scenario to 20, matching the data: `UPDATE simCurrentLoadScenario SET tls_id = 20;`.

Then the `RNK` zone will contain the following data:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | date_idx | rn | same_dt_cnt | has_real_dt | LOAD_TS_UTC | RECORD_SOURCE |
| ------ | ---------- | ------------- | ------------ | ---------------- | -------- | -- | ----------- | ----------- | ----------- | ------------- |
| 1011   | CI00001011 | Ida           | Cage         | 1900-01-01       | 1        | 1  | 1           | 0           | 20          | CRM           |
| 1012   | CI00001012 | Ines          | Castor       | 2025-01-02       | 1        | 1  | 1           | 1           | 20          | CRM           |
| 1012   | CI00001012 |               |              | 1900-01-01       | 2        | 2  | 1           | 1           | 20          | CRM           |
| 1013   | CI00001013 | I             | Clover       | 1900-01-01       | 1        | 1  | 2           | 0           | 20          | CRM           |
| 1013   | CI00001013 |               | Clover       | 1900-01-01       | 2        | 2  | 2           | 0           | 20          | CRM           |
| 1014   | CI00001014 | Ira           | Corbin       | 2025-01-02       | 1        | 1  | 2           | 1           | 20          | CRM           |
| 1014   | CI00001014 | Ida           | Corbin       | 2025-01-02       | 2        | 2  | 2           | 1           | 20          | CRM           |
| 1014   | CI00001014 |               | Corbin       | 1900-01-01       | 3        | 3  | 1           | 1           | 20          | CRM           |

The `date_idx` and `rn` fields have the same values in this example, but such behavior cannot be guaranteed in the general case. That is why a special `rn` field with additional sorting is used when selecting a single record from the ambiguous ones.

The temporary `amb` zone will contain the following data:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | date_idx | rn | same_dt_cnt | has_real_dt | LOAD_TS_UTC | RECORD_SOURCE | cst_status            |
| -----: | :--------- | :------------ | :----------- | :--------------- | -------: | -: | ----------: | ----------: | ----------: | :------------ | :-------------------- |
|   1011 | CI00001011 | Ida           | Cage         | 1900-01-01       |        1 |  1 |           1 |           0 |          20 | CRM           | ALL_DATES_INVALID     |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02       |        1 |  1 |           1 |           1 |          20 | CRM           | OK                    |
|   1012 | CI00001012 |               |              | 1900-01-01       |        2 |  2 |           1 |           1 |          20 | CRM           | OK                    |
|   1013 | CI00001013 | I             | Clover       | 1900-01-01       |        1 |  1 |           2 |           0 |          20 | CRM           | ALL_DATES_INVALID     |
|   1013 | CI00001013 |               | Clover       | 1900-01-01       |        2 |  2 |           2 |           0 |          20 | CRM           | ALL_DATES_INVALID     |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02       |        1 |  1 |           2 |           1 |          20 | CRM           | DUPLICATE_MAX_DATE    |
|   1014 | CI00001014 | Ida           | Corbin       | 2025-01-02       |        2 |  2 |           2 |           1 |          20 | CRM           | DUPLICATE_MAX_DATE    |
|   1014 | CI00001014 |               | Corbin       | 1900-01-01       |        3 |  3 |           1 |           1 |          20 | CRM           | OK                    |

The first single row with `cst_sk=1011` also has the status `ALL_DATES_INVALID` due to the invalid date. Rows whose status is not `OK` and where `rn=1` will be inserted into the `intCustomerAmb` table:

The contents of the `intCustomerAmb` table are as follows:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | cst_status         |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :----------------- |
|   1011 | CI00001011 | Ida           | Cage         | 1900-01-01       |          20 | CRM           | ALL_DATES_INVALID  |
|   1013 | CI00001013 | I             | Clover       | 1900-01-01       |          20 | CRM           | ALL_DATES_INVALID  |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02       |          20 | CRM           | DUPLICATE_MAX_DATE |

It contains three records: 1011 (invalid date), 1013 and 1014 (one selected from the duplicates each).

Now we can check the contents of the `STG` zone:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                          | cst_status |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :----------------------------- | :--------- |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02       |          20 | CRM           | `Ines\|Castor\|2025-01-02\|OK` | OK         |


It contains only one row with `cst_sk=1012`, since the second record has a real date and, despite the presence of another record with an empty date, the latest date can be determined unambiguously. This is the record that will be transferred from `STG` to `REF`.

When data from `intCustomerAmb` is added, the `refCustomer` table looks like this:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                                     | cst_status            |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :---------------------------------------- | :-------------------- |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02       |          20 | CRM           | Ines\|Castor\|2025-01-02\|OK              | OK                    |
|   1011 | CI00001011 | Ida           | Cage         | 1900-01-01       |          20 | CRM           | Ida\|Cage\|1900-01-01\|ALL_DATES_INVALID   | ALL_DATES_INVALID     |
|   1013 | CI00001013 | I             | Clover       | 1900-01-01       |          20 | CRM           | I\|Clover\|1900-01-01\|ALL_DATES_INVALID   | ALL_DATES_INVALID     |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02       |          20 | CRM           | Ira\|Corbin\|2025-01-02\|DUPLICATE_MAX_DATE| DUPLICATE_MAX_DATE    |

The contents of this table match the expected behavior of the pipeline.

Now let's fix the data in the next load, numbered 21.

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1011 | CI00001011 | Ida           | Cage         | 2025-01-02      |   21        |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   21        |
|   1013 | CI00001013 | I             | Clover       | 2025-01-02      |   21        |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02      |   21        |

Now the `intCustomerAmb` table will be empty, as there are no ambiguities in the input data. No second insert of data from it will occur.

All new data is in the `STG` zone:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                             | cst_status |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :-------------------------------- | :--------- |
|   1011 | CI00001011 | Ida           | Cage         | 2025-01-02       |          21 | CRM           | Ida\|Cage\|2025-01-02\|OK          | OK         |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02       |          21 | CRM           | Ines\|Castor\|2025-01-02\|OK       | OK         |
|   1013 | CI00001013 | I             | Clover       | 2025-01-02       |          21 | CRM           | I\|Clover\|2025-01-02\|OK          | OK         |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02       |          21 | CRM           | Ira\|Corbin\|2025-01-02\|OK        | OK         |

After the `UPSERT` is executed, all data in `refCustomer` is correct:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                               | cst_status |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :---------------------------------- | :--------- |
|   1011 | CI00001011 | Ida           | Cage         | 2025-01-02       |          21 | CRM           | Ida\|Cage\|2025-01-02\|OK            | OK         |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02       |          20 | CRM           | Ines\|Castor\|2025-01-02\|OK         | OK         |
|   1013 | CI00001013 | I             | Clover       | 2025-01-02       |          21 | CRM           | I\|Clover\|2025-01-02\|OK            | OK         |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02       |          21 | CRM           | Ira\|Corbin\|2025-01-02\|OK          | OK         |

Thus, this algorithm automatically ensures the maintenance of correct records in the refined `REF` zone when the input data is corrected.

### Multiple Business Keys

Earlier we handled empty keys, but input data may contain duplicates by surrogate key with different business keys:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1015 | CI00001015 | Imran         | C            | 2025-01-02      |   22        |
|   1015 | CI00001016 | Imran         | Curtis       | 2025-01-03      |   22        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-02      |   22        |
|   1017 | CIA0001017 | Ines          | Cedar        | 2025-01-02      |   22        |

In our implementation, each surrogate key must have only one business key.
The question arises: which business key should be chosen for the surrogate key `1017`, 'CI00001017' or 'CIA0001017'?
The input data does not provide an unambiguous answer to this question. For `1015`, the situation is more complex and realistic: it appears that when updating the date (from '2025-01-02' to '2025-01-03') and the last name (from 'C' to 'Curtis'), the CRM generated a new business key (from 'CI00001015' to 'CI00001016'). In our test data, there is an agreement that the surrogate key is part of the business key.
That is, both rows are "partially correct": one has the correct key, but an old date and last name; the other has a generated key that does not match the format of the surrogate key, but has a new date and the "correct" last name. It is impossible to choose the "correct" row based on the data - these are not "two customers" in a business sense, but a field desynchronization for a single customer.

Since facts reference the surrogate key, and it is the same in this case, we will compute an inferred business key using the previously introduced `rowid`. Similarly, we will copy such records into a separate `intCustomerInf` table, which will be populated by a separate CTE based on `tfmCustomer` (before `rnkCustomer`).
It is important to note that populating `intCustomerInf` must occur before computing `rnkCustomer`, which is used in `intCustomerAmb` and `stgCustomer`: in `rnkCustomer`, it is necessary to exclude the inferred surrogate keys from the input data. That is, `intCustomerInf` records will not flow into either `intCustomerAmb` or `stgCustomer`.

The selection by `rowid` is used solely to choose one row for a given `cst_sk`, to which we will assign a business key like '!INFERRED-cst_sk', for example, '!INFERRED-1017', since all these keys in the input data are actually invalid. This single row will be written to `intCustomerInf`, as one record is sufficient for both the filter and insertion into `refCustomer`. At the same time, in `logCustomer`, as in the case of date ambiguities, all invalid rows will be written for analysis, since we will not implement heuristic cause computation, and in the general case, this is complex.

Now the pipeline diagram will change:

```mermaid
flowchart TD
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   dlq("dlqCustomer")
   subgraph tfmProcess["rawCustomer to tfmCustomer"]
     field_rn["Rename fields"]
     field_fmt["Fields formatting"]
     cur_flt["Current load filter"]
     cur_flt --> field_fmt --> field_rn
   end
   subgraph infProcess["tfmCustomer to intCustomerInf"]
      flt_inf["Detect Inferred"]
      calc_inf["Calc Inferred"]
      flt_inf --> calc_inf
   end
   subgraph ambProcess["rnkCustomer to intCustomerAmb"]
     flt_amb["Filter ambiguous"]
     mrk_ambUniq["Mark unique"]
     flt_amb -.- mrk_ambUniq
   end
   subgraph rnkCalc["tfmCustomer to rnkCustomer"]
     excl_inf["Exclude inferred"]
     calc_rnk["Calc ranks"]
     excl_inf --> calc_rnk
   end
   subgraph bfStg["rnkCustomer to stgCustomer"]
      excl_amb["Exclude AMB"]
      sel_last["Last Date"]
      excl_amb --> sel_last
   end
   ambToRef["INSERT\nIF NOT EXISTS"]
   infToRef["INSERT\nIF NOT EXISTS"] 
   tfmTrans("tfmCustomer\n(Transform Zone)")
   infZone("intCustomerInf\n(INF Zone)")
   rnk("rnkCustomer\n(Rank Zone)")
   amb("intCustomerAmb\n(AMB Zone)") 
   stg("stgCustomer\n(Staging Zone)") 
   treat["UPSERT"]
   ref("refCustomer")
 end

 raw --> checkDLQ
 checkDLQ -->|No|tfmProcess
 checkDLQ -->|Yes|dlq
 tfmTrans --> infProcess
 infProcess --> infZone 
 infZone  -->|Exclude|rnkCalc
 infZone  --> infToRef 
 infToRef -->|"(3)"| ref
 tfmProcess --> tfmTrans
 rnk --> ambProcess

 tfmTrans --> rnkCalc
 rnkCalc --> rnk
 rnk --> bfStg 
 ambProcess  --> amb
 amb -->|Exclude| bfStg 
 amb --> ambToRef
 ambToRef -->|"(2)"| ref
 bfStg  --> stg
 stg --> treat  
 treat -->|"(1)"|ref

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef cGreyBlue fill:#9ad6d5,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef dashed stroke-dasharray:5 5;
classDef yell2 fill:#d8b569;
classDef red2 fill:#e87164;
classDef blueGreen fill:#ADD8E6;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;

class raw cBronze;
class Silver cSilver;
class ref lightGreen;
class treat,tfmProcess,ambProcess,bfStg,rnkCalc,ambToRef,infToRef,infProcess lightBlue;
class stg lightViolet;
class stg dashed;
class field_rn,field_fmt,cur_flt,calc_rnk,sel_last lightYellow;
class flt_amb,mrk_ambUniq,excl_amb,excl_inf,flt_inf,calc_inf lightYellow;
class tfmTrans cGreyBlue;
class checkDLQ cRose;
class dlq red2;
class amb,infZone cGreyYellow;
class rnk blueGreen;
class tfmTrans,rnk dashed;
```

We detect inferred records after the `tfmCustomer` zone and insert them into `intCustomerInf`. Next, we exclude such records from `rnkCustomer`. Inserting such inferred records into `refCustomer` is performed as the third step, after insertion from `intCustomerAmb` and only if there are no such records in `refCustomer`. That is, if there is already a valid record with the given surrogate key, it will remain.

Now we can move on to implementation, and we will start with the `intCustomerInf` table:

```SQL
DROP TABLE IF EXISTS intCustomerInf;

CREATE TABLE intCustomerInf (
    cst_sk           INTEGER,
    cst_code         TEXT,   -- '!INFERRED-cst_sk'
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
    cst_status       TEXT    -- 'INFERRED_BUSINESS_KEY'
);
```

The only status in this table has the value 'INFERRED_BUSINESS_KEY' for all inferred records.
Now the code that populates this table:

```SQL
DELETE FROM intCustomerInf;

WITH tfmCustomer AS
(
  -- see above
)
,inf AS (  --temp zone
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
)
INSERT INTO intCustomerInf (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, cst_status
)
SELECT
    cst_sk,
    concat_ws('-','!INFERRED',cst_sk) AS cst_code,
    cst_firstname,
    cst_lastname,
    cst_updated_date,
    LOAD_TS_UTC,
    RECORD_SOURCE,
    'INFERRED_BUSINESS_KEY' AS cst_status
FROM inf
WHERE key_cnt > 1
  AND rn = 1;
```

Since SQLite does not support `COUNT(DISTINCT ...)` in analytical queries, we use a trick with `DENSE_RANK()`, considering that there are no `NULL` values in the `cst_sk` and `cst_code` fields. The essence of the trick is that the sum of the ordinal number of an element from the beginning of the list and its number from the end of the list is always constant for all rows within a group. But the element itself is counted twice, so we need to subtract one.
For a group of one element, it will be `1+1-1=1`, which distinguishes it. The `key_cnt` field is the number of distinct `cst_code` values for a single `cst_sk`.

The contents of `intCustomerInf` are as follows:

| cst_sk | cst_code       | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | cst_status            |
| -----: | :------------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :-------------------- |
|   1015 | !INFERRED-1015 | Imran         | Curtis       | 2025-01-03       |          22 | CRM           | INFERRED_BUSINESS_KEY |
|   1017 | !INFERRED-1017 | Ines          | Cedar        | 2025-01-02       |          22 | CRM           | INFERRED_BUSINESS_KEY |

We modify the `rnkCustomer` implementation:

```SQL
, rnkCustomer AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC) AS date_idx,
        ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC, src_rowid DESC) AS rn,
        COUNT(*) OVER (PARTITION BY cst_sk, cst_updated_date) AS same_dt_cnt,
        MAX(CASE WHEN cst_updated_date <> '1900-01-01' THEN 1 ELSE 0 END)
            OVER (PARTITION BY cst_sk) AS has_real_dt,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM tfmCustomer
  -- **  exclude inferred ** 
    WHERE NOT EXISTS (SELECT 1 FROM intCustomerInf a WHERE a.cst_sk = tfmCustomer.cst_sk)
)
```

Now we exclude surrogate keys in `intCustomerInf` from `rnkCustomer`.

In addition, we need to fix `stgCustomer` as well:

```SQL
,stgCustomer AS
(
 SELECT 
   cst_sk,
   cst_code,
   cst_firstname,
   cst_lastname,
   cst_updated_date,
   LOAD_TS_UTC,
   RECORD_SOURCE,
   concat_ws('|',cst_code,cst_firstname,cst_lastname,cst_updated_date,'OK') AS HDIFF,
   'OK' AS cst_status
FROM rnkCustomer
WHERE date_idx = 1
AND NOT EXISTS (SELECT 1 FROM intCustomerAmb a WHERE a.cst_sk = rnkCustomer.cst_sk)
)
```

In order for a record in `refCustomer` to be updated when the `cst_code` changes, it must be included in `HDIFF`.

Now we write the query to add to `refCustomer` from `intCustomerInf`:

```SQL
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    concat_ws('|',cst_code, cst_firstname, cst_lastname, cst_updated_date, cst_status) AS HDIFF,
    cst_status
FROM intCustomerInf
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;
```

This query must be executed as the third step: after the `UPSERT` for `stgCustomer` and the insertion from `intCustomerAmb`.
For our data case, this is exactly what will insert records into `refCustomer`:

| cst_sk | cst_code       | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                                                                | cst_status            |
| -----: | :------------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :------------------------------------------------------------------- | :-------------------- |
|   1015 | !INFERRED-1015 | Imran         | Curtis       | 2025-01-03       |          22 | CRM           | !INFERRED-1015\|Imran\|Curtis\|2025-01-03\|INFERRED_BUSINESS_KEY      | INFERRED_BUSINESS_KEY |
|   1017 | !INFERRED-1017 | Ines          | Cedar        | 2025-01-02       |          22 | CRM           | !INFERRED-1017\|Ines\|Cedar\|2025-01-02\|INFERRED_BUSINESS_KEY        | INFERRED_BUSINESS_KEY |

Let's fix the data to be correct:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1015 | CI00001015 | Imran         | C            | 2025-01-02      |   23        |
|   1015 | CI00001015 | Imran         | Curtis       | 2025-01-03      |   23        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-02      |   23        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-03      |   23        |

With this load, nothing will be inserted into the `intCustomerInf` table.
After executing the `UPSERT` from `stgCustomer` to `refCustomer`, the data will become correct:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                                    | cst_status |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :--------------------------------------- | :--------- |
|   1015 | CI00001015 | Imran         | Curtis       | 2025-01-03       |          23 | CRM           | CI00001015\|Imran\|Curtis\|2025-01-03\|OK | OK         |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-03       |          23 | CRM           | CI00001017\|Ines\|Cedar\|2025-01-03\|OK   | OK         |

### Multiple Surrogate Keys for One Business Key

Earlier we handled multiple different business keys for one surrogate key, but input data may contain duplicates by business key with different surrogate keys:

| cst_id | cst_key    | cst_firstname | cst_lastname  | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :------------ | :-------------- | :---------- |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   24        |
|   1019 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   24        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   24        |
|   1021 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   24        |

Here the situation is similar to `cst_id=1015` from the previous section, but during the update, it was not the business key that was incremented, but the surrogate key.
The solution in this case is similar to the previous section — we need to collect such irregularities in a separate table `intCustomerDupBk` with the code `DUPLICATE_BUSINESS_KEY` and exclude them from all downstream processing, including the inferred data step (`intCustomerInf`), to add them to `refCustomer` in a separate step. Since the surrogate key is different for the records, we cannot choose a single record for `intCustomerDupBk` and are forced to insert all records.

An important difference from the previous case is that it is impossible to fix all invalid records in `refCustomer` within a single pipeline for the customer dimension: records with an additional surrogate key will remain in the dimension.
Indeed, let's say the second record with `cst_id=1019` was entered by mistake, and the real customer identifier is `cst_id=1018`. If we remove the record with `cst_id=1019` from the input data by correcting the name, last name, and date to eliminate the irregularity, it will still remain in the dimension.
It can only be deleted by a separate pipeline that analyzes facts and removes "orphaned" dimension records that are not used in facts. Such a pipeline makes sense to run separately in a maintenance window and update dimension records some time after loading, for example, a week later, so that corrections to the main record have already been made. It is possible to implement a "soft" delete - just mark the record as deleted. By this attribute, it can be excluded from the `dimCustomer` of the "gold" zone.
We will not consider such a separate pipeline in this article, as it depends on the sales fact, which will be considered in the next article.

The pipeline diagram, taking into account `intCustomerDupBk`, will be supplemented with new tables and processes:

```mermaid
flowchart TD
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   dlq("dlqCustomer")
   subgraph tfmProcess["rawCustomer to tfmCustomer"]
     field_rn["Rename fields"]
     field_fmt["Fields formatting"]
     cur_flt["Current load filter"]
     cur_flt --> field_fmt --> field_rn
   end
   subgraph dupbkProcess["tfmCustomer to intCustomerDupBk"]
     find_dupBK["Detect BK\n duplicates"] 
   end
   subgraph infProcess["tfmCustomer to intCustomerInf"]
      flt_dupBK["Exclude BK\n duplicates"]
      flt_inf["Detect Inferred"]
      calc_inf["Calc Inferred"]
      flt_dupBK-->flt_inf --> calc_inf
   end
   subgraph ambProcess["rnkCustomer to intCustomerAmb"]
     flt_amb["Filter ambiguous"]
     mrk_ambUniq["Mark unique"]
     flt_amb -.- mrk_ambUniq
   end
   subgraph rnkCalc["tfmCustomer to rnkCustomer"]
     excl_inf["Exclude inferred,\nBK duplicates"]
     calc_rnk["Calc ranks"]
     excl_inf --> calc_rnk
   end
   subgraph bfStg["rnkCustomer to stgCustomer"]
      excl_amb["Exclude AMB"]
      sel_last["Last Date"]
      excl_amb --> sel_last
   end
   ambToRef["INSERT\nIF NOT EXISTS"]
   infToRef["INSERT\nIF NOT EXISTS"]
   dupbkToRef["INSERT\nIF NOT EXISTS"]
   tfmTrans("tfmCustomer\n(Transform Zone)")
   infZone("intCustomerInf\n(INF Zone)")
   dupbkZone("intCustomerDupBk\n(DBK Zone)")
   rnk("rnkCustomer\n(Rank Zone)")
   amb("intCustomerAmb\n(AMB Zone)")
   stg("stgCustomer\n(Staging Zone)")
   treat["UPSERT"]
   ref("refCustomer")
 end

 raw --> checkDLQ
 checkDLQ -->|No|tfmProcess
 checkDLQ -->|Yes|dlq
 tfmTrans --> infProcess
 tfmTrans -->  dupbkProcess
 dupbkProcess --> dupbkZone
 dupbkZone --> |Exclude| infProcess
 infProcess --> infZone 
 infZone  -->|Exclude|rnkCalc
 dupbkZone -->|Exclude|rnkCalc
 infZone  --> infToRef
 infToRef -->|"(3)"| ref
 tfmProcess --> tfmTrans
 rnk --> ambProcess

 tfmTrans --> rnkCalc
 rnkCalc --> rnk
 rnk --> bfStg
 ambProcess  --> amb
 amb -->|Exclude| bfStg
 amb --> ambToRef
 ambToRef -->|"(2)"| ref
 bfStg  --> stg
 stg --> treat
 treat -->|"(1)"|ref
 dupbkZone --> dupbkToRef
 dupbkToRef -->|"(4)"|ref

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef cGreyBlue fill:#9ad6d5,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef dashed stroke-dasharray:5 5;
classDef yell2 fill:#d8b569;
classDef red2 fill:#e87164;
classDef blueGreen fill:#ADD8E6;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;

class raw cBronze
class Silver cSilver
class ref lightGreen
class treat,tfmProcess,ambProcess,bfStg,rnkCalc,ambToRef,infToRef,infProcess,dupbkProcess,dupbkToRef lightBlue
class stg lightViolet
class stg dashed
class field_rn,field_fmt,cur_flt,calc_rnk,sel_last,find_dupBK lightYellow
class flt_amb,mrk_ambUniq,excl_amb,excl_inf,flt_inf,calc_inf,flt_dupBK lightYellow
class tfmTrans cGreyBlue
class checkDLQ cRose
class dlq red2
class amb,infZone,dupbkZone cGreyYellow
class rnk blueGreen
class tfmTrans,rnk dashed
```

We detect business key duplicates after the `tfmCustomer` zone and insert them into `intCustomerDupBk`. Next, we exclude such records from `rnkCustomer`, as well as when calculating inferred records in the block `tfmCustomer to intCustomerInf`. Inserting business key duplicates into `refCustomer` is performed as the fourth step, after insertion from `stgCustomer`, `intCustomerAmb`, and `intCustomerInf`, only if there are no such records in `refCustomer`. That is, if there is already a valid record with the given surrogate key and business key, it will remain.

Now we can move on to implementation and start with the `intCustomerDupBk` table:

```SQL
DROP TABLE IF EXISTS intCustomerDupBk;

CREATE TABLE intCustomerDupBk (
    cst_sk           INTEGER,
    cst_code         TEXT,  -- same business key
    cst_firstname    TEXT,
    cst_lastname     TEXT,
    cst_updated_date TEXT,
    LOAD_TS_UTC      INTEGER,
    RECORD_SOURCE    TEXT,
    cst_status       TEXT   -- 'DUPLICATE_BUSINESS_KEY'
);
```

The only status in this table has the value 'DUPLICATE_BUSINESS_KEY' for all records.
The code that populates this table:

```SQL
DELETE FROM intCustomerDupBk;

WITH tfmCustomer AS
(
  -- see above
)
, dup AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        LOAD_TS_UTC,
        RECORD_SOURCE,
         --  cst_sk count per cst_code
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
FROM dup
WHERE sk_cnt > 1;
```

All duplicates are inserted into the table, unlike previous implementations:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | cst_status             |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :--------------------- |
|   1018 | CI00001018 | Ingrid        | C            | 2025-01-02       |          24 | CRM           | DUPLICATE_BUSINESS_KEY |
|   1019 | CI00001018 | Ingrid        | Callow       | 2025-01-03       |          24 | CRM           | DUPLICATE_BUSINESS_KEY |
|   1020 | CI00001020 | Ivor          | C            | 2025-01-02       |          24 | CRM           | DUPLICATE_BUSINESS_KEY |
|   1021 | CI00001020 | Ivor          | Crosby       | 2025-01-03       |          24 | CRM           | DUPLICATE_BUSINESS_KEY |

Modification of the CTE `inf` for populating `intCustomerInf`:

```SQL
,inf AS (  --temp zone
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
    WHERE NOT EXISTS (SELECT 1 FROM intCustomerDupBk d WHERE d.cst_sk = tfmCustomer.cst_sk)
)
```

Modification of `rnkCustomer`:

```SQL
, rnkCustomer AS (
    SELECT
        cst_sk,
        cst_code,
        cst_firstname,
        cst_lastname,
        cst_updated_date,
        ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC) AS date_idx,
        ROW_NUMBER() OVER (PARTITION BY cst_sk ORDER BY cst_updated_date DESC, src_rowid DESC) AS rn,
        COUNT(*) OVER (PARTITION BY cst_sk, cst_updated_date) AS same_dt_cnt,
        MAX(CASE WHEN cst_updated_date <> '1900-01-01' THEN 1 ELSE 0 END)
            OVER (PARTITION BY cst_sk) AS has_real_dt,
        LOAD_TS_UTC,
        RECORD_SOURCE
    FROM tfmCustomer
  -- **  exclude inferred ** 
    WHERE NOT EXISTS (SELECT 1 FROM intCustomerInf a WHERE a.cst_sk = tfmCustomer.cst_sk)
      AND NOT EXISTS (SELECT 1 FROM intCustomerDupBk d WHERE d.cst_sk = tfmCustomer.cst_sk)
)
```

Insertion from `intCustomerDupBk` into `refCustomer`:

```SQL
INSERT INTO refCustomer (
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE, HDIFF, cst_status
)
SELECT
    cst_sk, cst_code, cst_firstname, cst_lastname, cst_updated_date,
    LOAD_TS_UTC, RECORD_SOURCE,
    concat_ws('|', cst_code, cst_firstname, cst_lastname, cst_updated_date, cst_status) AS HDIFF,
    cst_status
FROM intCustomerDupBk
WHERE true
ON CONFLICT(cst_sk) DO NOTHING;
```

The following records will be in `refCustomer`:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                                                          | cst_status             |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :------------------------------------------------------------- | :--------------------- |
|   1018 | CI00001018 | Ingrid        | C            | 2025-01-02       |          24 | CRM           | CI00001018\|Ingrid\|C\|2025-01-02\|DUPLICATE_BUSINESS_KEY       | DUPLICATE_BUSINESS_KEY |
|   1019 | CI00001018 | Ingrid        | Callow       | 2025-01-03       |          24 | CRM           | CI00001018\|Ingrid\|Callow\|2025-01-03\|DUPLICATE_BUSINESS_KEY | DUPLICATE_BUSINESS_KEY |
|   1020 | CI00001020 | Ivor          | C            | 2025-01-02       |          24 | CRM           | CI00001020\|Ivor\|C\|2025-01-02\|DUPLICATE_BUSINESS_KEY         | DUPLICATE_BUSINESS_KEY |
|   1021 | CI00001020 | Ivor          | Crosby       | 2025-01-03       |          24 | CRM           | CI00001020\|Ivor\|Crosby\|2025-01-03\|DUPLICATE_BUSINESS_KEY   | DUPLICATE_BUSINESS_KEY |

Now let's fix the data to be correct:

| cst_id | cst_key    | cst_firstname | cst_lastname  | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :------------ | :-------------- | :---------- |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   25        |
|   1018 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   25        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   25        |
|   1020 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   25        |

There will be no records in the `intCustomerDupBk` table, and after executing the main `UPSERT` in `refCustomer`, the following records will be present:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | HDIFF                                                          | cst_status             |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :------------------------------------------------------------- | :--------------------- |
|   1018 | CI00001018 | Ingrid        | Callow       | 2025-01-03       |          25 | CRM           | CI00001018\|Ingrid\|Callow\|2025-01-03\|OK                     | OK                     |
|   1019 | CI00001018 | Ingrid        | Callow       | 2025-01-03       |          24 | CRM           | CI00001018\|Ingrid\|Callow\|2025-01-03\|DUPLICATE_BUSINESS_KEY | DUPLICATE_BUSINESS_KEY |
|   1020 | CI00001020 | Ivor          | Crosby       | 2025-01-03       |          25 | CRM           | CI00001020\|Ivor\|Crosby\|2025-01-03\|OK                       | OK                     |
|   1021 | CI00001020 | Ivor          | Crosby       | 2025-01-03       |          24 | CRM           | CI00001020\|Ivor\|Crosby\|2025-01-03\|DUPLICATE_BUSINESS_KEY   | DUPLICATE_BUSINESS_KEY |

Records with `cst_sk=1018,1020` were successfully fixed. "Orphaned" records with `cst_sk=1019,1021` remained, and this is the expected behavior of the pipeline.

### Duplicate Input Rows

Let's assume that to correct the previous case, the data is provided with duplicates:

| cst_id | cst_key    | cst_firstname | cst_lastname  | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :------------ | :-------------- | :---------- |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   25        |
|   1018 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   25        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   25        |
|   1020 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   25        |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   25        |
|   1018 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   25        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   25        |
|   1020 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   25        |

For example, a failure might have occurred, and data from a backup was added, duplicating the previous records.
Such a scenario will lead to the false appearance of rows in `intCustomerAmb`:

| cst_sk | cst_code   | cst_firstname | cst_lastname | cst_updated_date | LOAD_TS_UTC | RECORD_SOURCE | cst_status             |
| -----: | :--------- | :------------ | :----------- | :--------------- | ----------: | :------------ | :--------------------- |
|   1018 | CI00001018 | Ingrid        | Callow       | 2025-01-03       |          25 | CRM           | DUPLICATE_MAX_DATE     |
|   1020 | CI00001020 | Ivor          | Crosby       | 2025-01-03       |          25 | CRM           | DUPLICATE_MAX_DATE     |

To prevent this pipeline behavior, such duplicates across all fields should be eliminated before reaching `tfmCustomer`. This requires introducing an additional temporary CTE zone specifically for deduplication, from which `tfmCustomer` will read data instead of reading directly from `rawCustomer`.

At first glance, this zone could be easily implemented using the `DISTINCT` operator, for example, like this:

```SQL
WITH dedupCustomer AS 
(
 SELECT DISTINCT rc.*
 FROM rawCustomer AS rc
 INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
 WHERE
 (
   rc.cst_id IS NOT NULL AND
   rc.cst_key IS NOT NULL AND
   TRIM(rc.cst_key) <> ''
 )
)
```

However, the `DISTINCT` operator is resource-intensive and scales poorly. Analytical functions grouping (`PARTITION BY`) across all fields would also be resource-intensive. A more reasonable approach is to add an extra `HROW` field to the `RAW` zone. It serves the same purpose as the `HDIFF` field in the `refCustomer` table, but it concatenates all fields except `LOAD_TS_UTC`, since the latter is already used in the filter:

```SQL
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
```

The "Bronze" zone diagram is transformed as follows:

```mermaid
flowchart LR
  sim(["simCustomer"])
  subgraph raw["Bronze Zone"]
   subgraph rawProcess["Process simCustomer to rawCustomer"]
     field_utc["Add LOAD_TS_UTC"]
     field_src["Add RECORD_SOURCE"]
     field_hrow["Calc and Add HROW"]
   end
   raw_p("rawCustomer")
 end
rawProcess --> raw_p
sim --> raw

classDef cBronze fill:#CD7F32;
classDef cBrown fill:#f5b982;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;

class sim cBrown
class raw cBronze
class rawProcess lightBlue
class field_utc,field_src,field_hrow lightYellow
class raw_p lightViolet
```

The additional technical deduplication zone can leverage the `HROW` field to group and subsequently exclude duplicates in `tfmCustomer`:

```SQL
WITH dedupCustomer AS
(
 SELECT rc.*,
    rc.rowid AS src_rowid,
    ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
    COUNT(*) OVER (PARTITION BY rc.HROW) AS same_row_cnt
 FROM rawCustomer AS rc
 INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
 WHERE
 (
   rc.cst_id IS NOT NULL AND
   rc.cst_key IS NOT NULL AND
   TRIM(rc.cst_key) <> ''
 )
)
,tfmCustomer AS
(
 SELECT 
    cst_id AS cst_sk,
    TRIM(cst_key) AS cst_code,
    TRIM( COALESCE(cst_firstname,'') ) AS cst_firstname,
    TRIM( COALESCE(cst_lastname,'') ) AS cst_lastname,
    CASE
      WHEN cst_create_date IS NULL
        THEN  '1900-01-01'
      WHEN date(TRIM(cst_create_date)) IS NULL
        OR date(TRIM(cst_create_date)) <> TRIM(cst_create_date)
        THEN  '1900-01-01'
     ELSE date(TRIM(cst_create_date))
    END AS cst_updated_date,
    TRIM(cst_create_date) AS cst_create_date,
    src_rowid,
    LOAD_TS_UTC,
    RECORD_SOURCE
 FROM dedupCustomer
 WHERE rn = 1
)
```

In subsequent zones, the `HROW` field is no longer required, as it can be unambiguously derived from the other fields. In the future, simple concatenation can be replaced by calculating a hash function for such a string. The additional `same_row_cnt` field is intended for logging information specifically about rows that have duplicates.

The full diagram is transformed as follows:

```mermaid
flowchart TD
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   dlq("dlqCustomer")
   subgraph dedup["raw to dedupCustomer"]
     dedup_calc["Calculate duplicates"]
   end
   dedupZone("dedupCustomer\n(DEDUP Zone)")
   subgraph tfmProcess["dedupCustomerto tfmCustomer"]
     field_rn["Rename fields"]
     field_fmt["Fields formatting"]
     cur_flt["Current load filter"]
     dup_flt["Filter unique rows"]
     cur_flt --> dup_flt --> field_fmt --> field_rn
   end
   subgraph dupbkProcess["tfmCustomer to intCustomerDupBk"]
     find_dupBK["Detect BK\n duplicates"]
   end
   subgraph infProcess["tfmCustomer to intCustomerInf"]
      flt_dupBK["Exclude BK\n duplicates"]
      flt_inf["Detect Inferred"]
      calc_inf["Calc Inferred"]
      flt_dupBK-->flt_inf --> calc_inf
   end
   subgraph ambProcess["rnkCustomer to intCustomerAmb"]
     flt_amb["Filter ambiguous"]
     mrk_ambUniq["Mark unique"]
     flt_amb -.- mrk_ambUniq
   end
   subgraph rnkCalc["tfmCustomer to rnkCustomer"]
     excl_inf["Exclude inferred,\nBK duplicates"]
     calc_rnk["Calc ranks"]
     excl_inf --> calc_rnk
   end
   subgraph bfStg["rnkCustomer to stgCustomer"]
      excl_amb["Exclude AMB"]
      sel_last["Last Date"]
      excl_amb --> sel_last
   end
   ambToRef["INSERT\nIF NOT EXISTS"]
   infToRef["INSERT\nIF NOT EXISTS"]
   dupbkToRef["INSERT\nIF NOT EXISTS"]
   tfmTrans("tfmCustomer\n(Transform Zone)")
   infZone("intCustomerInf\n(INF Zone)")
   dupbkZone("intCustomerDupBk\n(DBK Zone)")
   rnk("rnkCustomer\n(Rank Zone)")
   amb("intCustomerAmb\n(AMB Zone)")
   stg("stgCustomer\n(Staging Zone)")
   treat["UPSERT"]
   ref("refCustomer")
 end

 raw --> checkDLQ
 checkDLQ -->|No|dedup
 dedup --> dedupZone
 dedupZone --> tfmProcess
 checkDLQ -->|Yes|dlq
 tfmTrans --> infProcess
 tfmTrans --> dupbkProcess
 dupbkProcess --> dupbkZone
 dupbkZone -->|Exclude|infProcess
 infProcess --> infZone
 infZone -->|Exclude|rnkCalc
 dupbkZone -->|Exclude|rnkCalc
 infZone --> infToRef
 infToRef -->|"(3)"| ref
 tfmProcess --> tfmTrans
 rnk --> ambProcess

 tfmTrans --> rnkCalc
 rnkCalc --> rnk
 rnk --> bfStg 
 ambProcess --> amb
 amb -->|Exclude| bfStg
 amb --> ambToRef
 ambToRef -->|"(2)"| ref
 bfStg --> stg
 stg --> treat
 treat -->|"(1)"|ref
 dupbkZone --> dupbkToRef
 dupbkToRef -->|"(4)"|ref

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef cGreyBlue fill:#9ad6d5,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef dashed stroke-dasharray:5 5;
classDef yell2 fill:#d8b569;
classDef red2 fill:#e87164;
classDef blueGreen fill:#ADD8E6;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;

class raw cBronze
class Silver cSilver
class ref lightGreen
class treat,tfmProcess,ambProcess,bfStg,rnkCalc,ambToRef,infToRef,infProcess lightBlue
class dupbkProcess,dupbkToRef,dedup lightBlue
class stg lightViolet
class stg dashed
class field_rn,field_fmt,cur_flt,calc_rnk,sel_last,find_dupBK lightYellow
class flt_amb,mrk_ambUniq,excl_amb,excl_inf,flt_inf,calc_inf,flt_dupBK lightYellow
class dedup_calc,dup_flt lightYellow
class tfmTrans,dedupZone cGreyBlue
class checkDLQ cRose
class dlq red2
class amb,infZone,dupbkZone cGreyYellow
class rnk blueGreen
class tfmTrans,rnk,dedupZone dashed
```

Deduplication is performed after filtering `DLQ` records and within the `dedupCustomer to tfmCustomer` (former `rawCustomer to tfmCustomer`) process via `Filter unique rows`, because the `dedupCustomer` zone merely provides information about the presence of duplicates for each record.

Additionally, instances of duplicate rows will be written to `logCustomer`, and it is sufficient to log just one row from the set of duplicates.

### Pipeline Operation Log

Earlier we introduced `logCustomer` to record all invalid records processed by the pipeline, with classification by type of invalidity.
With such a log in place, the `dlqCustomer` zone introduced at the very beginning becomes redundant, as the same information can be written to `logCustomer`.
Taking logging into account, the full diagram is transformed as follows:

```mermaid
flowchart TD
 raw["rawCustomer"]
 subgraph Silver["Silver Zone"]
   checkDLQ{"Invalid keys?"}
   log("logCustomer")
   subgraph dedup["raw to dedupCustomer"]
     dedup_calc["Calculate duplicates"]
   end
   dedupZone("dedupCustomer\n(DEDUP Zone)")
   subgraph tfmProcess["rawCustomer to tfmCustomer"]
     field_rn["Rename fields"]
     field_fmt["Fields formatting"]
     cur_flt["Current load filter"]
     dup_flt["Filter unique rows"]
     cur_flt --> field_fmt --> field_rn --> dup_flt
   end
   subgraph dupbkProcess["tfmCustomer to intCustomerDupBk"]
     find_dupBK["Detect BK\n duplicates"]
   end
   subgraph infProcess["tfmCustomer to intCustomerInf"]
      flt_dupBK["Exclude BK\n duplicates"]
      flt_inf["Detect Inferred"]
      calc_inf["Calc Inferred"]
      flt_dupBK-->flt_inf --> calc_inf
   end
   subgraph ambProcess["rnkCustomer to intCustomerAmb"]
     flt_amb["Filter ambiguous"]
     mrk_ambUniq["Mark unique"]
     flt_amb -.- mrk_ambUniq
   end
   subgraph rnkCalc["tfmCustomer to rnkCustomer"]
     excl_inf["Exclude inferred,\nBK duplicates"]
     calc_rnk["Calc ranks"]
     excl_inf --> calc_rnk
   end
   subgraph bfStg["rnkCustomer to stgCustomer"]
      excl_amb["Exclude AMB"]
      sel_last["Last Date"]
      excl_amb --> sel_last
   end
   ambToRef["INSERT\nIF NOT EXISTS"]
   infToRef["INSERT\nIF NOT EXISTS"]
   dupbkToRef["INSERT\nIF NOT EXISTS"]
   tfmTrans("tfmCustomer\n(Transform Zone)")
   infZone("intCustomerInf\n(INF Zone)")
   dupbkZone("intCustomerDupBk\n(DBK Zone)")
   rnk("rnkCustomer\n(Rank Zone)")
   amb("intCustomerAmb\n(AMB Zone)")
   stg("stgCustomer\n(Staging Zone)")
   treat["UPSERT"]
   ref("refCustomer")
   dupSel["ONE ROW OF\n EACH DUPLICATE"]
 end

 raw --> checkDLQ
 checkDLQ -->|No|dedup
 dedup --> dedupZone
 dedupZone --> tfmProcess
 checkDLQ -->|Yes|log
 tfmTrans --> infProcess
 tfmTrans --> dupbkProcess
 dupbkProcess --> dupbkZone
 dupbkZone -->|Exclude| infProcess
 infProcess --> infZone
 infZone -->|Exclude|rnkCalc
 dupbkZone -->|Exclude|rnkCalc
 infZone --> infToRef
 infToRef -->|"(3)"| ref
 tfmProcess --> tfmTrans
 rnk --> ambProcess

 tfmTrans --> rnkCalc
 rnkCalc --> rnk
 rnk --> bfStg
 ambProcess --> amb
 amb -->|Exclude| bfStg
 amb --> ambToRef
 ambToRef -->|"(2)"| ref
 bfStg --> stg
 stg --> treat
 treat -->|"(1)"|ref
 dupbkZone --> dupbkToRef
 dupbkToRef -->|"(4)"|ref

 infZone --> log
 amb --> log
 dupbkZone --> log
 dedupZone --> dupSel --> log

classDef cRose fill:#ffe6e4,stroke-width:2px;
classDef cGreyYellow fill:#FFD600,stroke-width:2px;
classDef cGreyBlue fill:#9ad6d5,stroke-width:2px;
classDef lightBlue fill:#e1f5fe,stroke:#0288d1,stroke-width:3px;
classDef lightYellow fill:#fff3e0,stroke:#f57c00,stroke-width:2px;
classDef lightGreen fill:#e8f5e9,stroke:#388e3c,stroke-width:2px;
classDef lightViolet fill:#f3e5f5,stroke:#9c27b0,stroke-width:2px;
classDef dashed stroke-dasharray:5 5;
classDef yell2 fill:#d8b569;
classDef red2 fill:#e87164;
classDef blueGreen fill:#ADD8E6;

classDef cBronze fill:#CD7F32;
classDef cSilver fill:#C0C0C0;
classDef cGold fill:#FFD700;
classDef bld stroke-width:5px;

class raw cBronze
class Silver cSilver
class ref lightGreen
class treat,tfmProcess,ambProcess,bfStg,rnkCalc,ambToRef,infToRef,infProcess lightBlue
class dupbkProcess,dupbkToRef,dedup,dupSel lightBlue
class stg lightViolet
class stg dashed
class field_rn,field_fmt,cur_flt,calc_rnk,sel_last,find_dupBK lightYellow
class flt_amb,mrk_ambUniq,excl_amb,excl_inf,flt_inf,calc_inf,flt_dupBK lightYellow
class dedup_calc,dup_flt lightYellow
class tfmTrans,dedupZone cGreyBlue
class checkDLQ cRose
class log yell2
class log bld
class amb,infZone,dupbkZone cGreyYellow
class rnk blueGreen
class tfmTrans,rnk,dedupZone dashed
```

The log writing code can be represented as follows:

```SQL
WITH dedupCustomer AS
(
 SELECT rc.*,
    rc.rowid AS src_rowid,
    ROW_NUMBER() OVER (PARTITION BY rc.HROW ORDER BY rc.rowid ASC) AS rn,
    COUNT(*) OVER (PARTITION BY rc.HROW) AS same_row_cnt
 FROM rawCustomer AS rc
 INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
 WHERE
 (
   rc.cst_id IS NOT NULL AND
   rc.cst_key IS NOT NULL AND
   TRIM(rc.cst_key) <> ''
 )
)
INSERT INTO logCustomer
SELECT
    *,
    'SOURCE_DUPLICATE_ROW' AS cst_status
FROM dedupCustomer
WHERE rn = 1 AND same_row_cnt > 1

UNION ALL

SELECT 
   rc.*,
   'SOURCE_DLQ_ROW' AS cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
   ON cls.tls_id = rc.LOAD_TS_UTC
WHERE 
 rc.cst_id IS NULL OR 
 rc.cst_key IS NULL OR
 TRIM(rc.cst_key) = ''

UNION ALL

SELECT 
    rc.*,
    amb.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
  ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerAmb AS amb
  ON rc.cst_id = amb.cst_sk

UNION ALL

SELECT 
    rc.*,
    inf.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
  ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerInf AS inf
  ON rc.cst_id = inf.cst_sk
  
UNION ALL

SELECT 
    rc.*,
    dup.cst_status
FROM rawCustomer AS rc
INNER JOIN simCurrentLoadScenario AS cls
  ON cls.tls_id = rc.LOAD_TS_UTC
INNER JOIN intCustomerDupBk AS dup
  ON rc.cst_id = dup.cst_sk
```

For code brevity, the wildcard `*` is used, but it should be understood that the `logCustomer` table does not have the `HROW` and `src_rowid` fields that `dedupCustomer` adds, so such code would not work. The wildcard `*` is used only to illustrate the algorithm. The code on GitHub explicitly lists all selected fields for correct operation.

### Testing Scenarios for Invalid Records in the Simulator

Previously, we used test data that could be written directly to `rawCustomer` with a specific `LOAD_TS_UTC` timestamp, so that we could make it current with a query like `UPDATE simCurrentLoadScenario SET tls_id = 24;`, and use it for query debugging.
Now that the robust pipeline is fully implemented, it makes sense to move this data to the simulator for more convenient use.
The categories of invalid data are as follows:

1. Invalid data without key field values, which cannot be used in facts (DLQ).
2. Invalid dates that lead to ambiguities (AMB) (`LOAD_TS_UTC 20,21`).
3. Multiple business keys for one surrogate key (INF) (`LOAD_TS_UTC 22,23`).
4. Multiple surrogate keys for one business key (DupBk) (`LOAD_TS_UTC 24,25`).
5. Duplicate input rows (`LOAD_TS_UTC 25`).

Recovery data is presented in pairs: first invalid data, then correct data that automatically fixes the issues. For items 1 and 5, no recovery data is needed because these records are simply filtered out, bypass the rest of the pipeline, and are written only to the log.
Moreover, for case 5 correction, the correct data is deduplicated.

The list above is arranged in the order of describing the cases of invalid data processing. After we have fully implemented the pipeline, it makes sense to change the order of test cases according to the order of their processing in the pipeline, change `LOAD_TS_UTC` in the same order, and add data.
Then the verification order and `LOAD_TS_UTC` timestamps will be as follows:

1. Invalid data without key field values, which cannot be used in facts (DLQ):
   * three invalid rows:
      * one with `cst_id=NULL`
      * one with `cst_key=NULL`
      * one with `cst_key=''` (empty string)
   * `LOAD_TS_UTC = 20`
   * for such rows we will take one row from the ambiguity data (AMB) and adjust the fields
   * expected behavior: three rows in the log with code 'SOURCE_DLQ_ROW', no rows in `refCustomer`
2. Duplicate input rows:
   * five correct rows:
      * two pairs of duplicates (4 rows) from data (DupBk), (INF)
      * one row without duplicates from (AMB)
   * `LOAD_TS_UTC = 21`
   * expected behavior: two rows in the log with code 'SOURCE_DUPLICATE_ROW'
   * three rows in `refCustomer`
   * correct rows will then be used in subsequent cases to verify that they are not updated
3. Invalid dates that lead to ambiguities (AMB):
   * four different surrogate keys, repeating the test scenario from the section
      * one pair from (AMB), the same as in case 2.
      * second pair from (AMB)
   * `LOAD_TS_UTC = 22` for invalid rows
   * `LOAD_TS_UTC = 23` for correct rows that fix the data
   * expected behavior: as described above in the section, one of the rows should not be updated since it already exists in `refCustomer`
   * when correct rows are entered, results in `refCustomer` are corrected
4. Multiple business keys for one surrogate key (INF):
   * two pairs of invalid rows with one surrogate key and different business keys
      * one pair from (INF), the same as in case 2.
      * second pair from (INF)
   * `LOAD_TS_UTC = 24` for invalid rows
   * `LOAD_TS_UTC = 25` for correct rows that fix the data
   * expected behavior: as described above in the section, one of the rows should not be updated since it already exists in `refCustomer`
   * when correct rows are entered, results in `refCustomer` are corrected
5. Multiple surrogate keys for one business key (DupBk):
   * two pairs of invalid rows with one business key and different surrogate keys
      * one pair from (DupBk), the same as in case 2.
      * second pair from (DupBk)
   * `LOAD_TS_UTC = 26` for invalid rows
   * `LOAD_TS_UTC = 27` for correct rows that fix part of the data
   * expected behavior: as described above in the section, one of the rows should not be updated since it already exists in `refCustomer`
   * the other three are added to `refCustomer`
   * when correct rows are entered, results in `refCustomer` are corrected, except for the incorrect surrogate keys

The methodology is better shown with specific examples.

For the (AMB) case, we had the following invalid set:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1011 | CI00001011 | Ida           | Cage         | 010125          |   20        |
|   1012 | CI00001012 | *NULL*        | *NULL*       | *NULL*          |   20        |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   20        |
|   1013 | CI00001013 | *NULL*        | Clover       | *NULL*          |   20        |
|   1013 | CI00001013 | I             | Clover       | *NULL*          |   20        |
|   1014 | CI00001014 | *NULL*        | Corbin       | *NULL*          |   20        |
|   1014 | CI00001014 | Ida           | Corbin       | 2025-01-02      |   20        |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02      |   20        |

We take the first three `cst_id` values from them and compose data for testing scenario 1 (DLQ):

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
| *NULL* | CI00001011 | Ida           | Cage         | 2025-01-02      |   20        |
|   1012 | *NULL*     | Ines          | Castor       | 2025-01-02      |   20        |
|   1013 | ''         | I             | Clover       | 2025-01-02      |   20        |

Such data should not pass through the pipeline.

Next, for scenario 2, we select correct rows from (DupBk), (INF) with duplicates and one from (AMB):

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   21        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-02      |   21        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-03      |   21        |
|   1018 | CI00001018 | Ingrid        | Callow       | 2025-01-03      |   21        |
|   1018 | CI00001018 | Ingrid        | Callow       | 2025-01-03      |   21        |

Row `cst_id=1012` was for (AMB), `cst_id=1017` was for (INF) - we take two identical ones, `cst_id=1018` was for (DupBk) - we also take two identical ones.
Then deduplication will leave one row from each set of duplicates, and in `refCustomer` there will be one row per surrogate key to verify `INSERT... DO NOTHING` in case of invalid data.

Next, we take data from the considered scenarios, changing `LOAD_TS_UTC`.
For scenario 3, the set will be as follows:

Invalid data:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1011 | CI00001011 | Ida           | Cage         | 010125          |   22        |
|   1012 | CI00001012 | *NULL*        | *NULL*       | *NULL*          |   22        |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   22        |
|   1013 | CI00001013 | *NULL*        | Clover       | *NULL*          |   22        |
|   1013 | CI00001013 | I             | Clover       | *NULL*          |   22        |
|   1014 | CI00001014 | *NULL*        | Corbin       | *NULL*          |   22        |
|   1014 | CI00001014 | Ida           | Corbin       | 2025-01-02      |   22        |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02      |   22        |

Correct data:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1011 | CI00001011 | Ida           | Cage         | 2025-01-02      |   23        |
|   1012 | CI00001012 | Ines          | Castor       | 2025-01-02      |   23        |
|   1013 | CI00001013 | I             | Clover       | 2025-01-02      |   23        |
|   1014 | CI00001014 | Ira           | Corbin       | 2025-01-02      |   23        |

For scenario 4, the set will be as follows:

Invalid data:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1015 | CI00001015 | Imran         | C            | 2025-01-02      |   24        |
|   1015 | CI00001016 | Imran         | Curtis       | 2025-01-03      |   24        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-02      |   24        |
|   1017 | CIA0001017 | Ines          | Cedar        | 2025-01-02      |   24        |

Correct data:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :----------- | :-------------- | :---------- |
|   1015 | CI00001015 | Imran         | C            | 2025-01-02      |   25        |
|   1015 | CI00001015 | Imran         | Curtis       | 2025-01-03      |   25        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-02      |   25        |
|   1017 | CI00001017 | Ines          | Cedar        | 2025-01-03      |   25        |

For scenario 5, the set will be as follows:

Invalid data:

| cst_id | cst_key    | cst_firstname | cst_lastname  | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :------------ | :-------------- | :---------- |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   26        |
|   1019 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   26        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   26        |
|   1021 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   26        |

Correct data:

| cst_id | cst_key    | cst_firstname | cst_lastname  | cst_create_date | LOAD_TS_UTC |
| -----: | :--------- | :------------ | :------------ | :-------------- | :---------- |
|   1018 | CI00001018 | Ingrid        | C             | 2025-01-02      |   27        |
|   1018 | CI00001018 | Ingrid        | Callow        | 2025-01-03      |   27        |
|   1020 | CI00001020 | Ivor          | C             | 2025-01-02      |   27        |
|   1020 | CI00001020 | Ivor          | Crosby        | 2025-01-03      |   27        |

It should be recalled that the simulator table `simTestLoadScenario` has the following format:

| tls_id | tls_name | tls_description                        | tls_Customer_load_id | tls_Product_load_id | tls_Sales_load_id |
| ------ | -------- | -------------------------------------- | -------------------- | ------------------- | ----------------- |
| 1      | C-VT01   | Customer valid test initial load       | 1                    | 0                   | 0                 |
| 2      | C-VT02   | Customer valid test incremental load 1 | 3                    | 0                   | 0                 |
| 3      | C-VT03   | Customer valid test incremental load 2 | 7                    | 0                   | 0                 |
| ...    | ...      | ...                                    | ...                  | ...                 | ...               |
| 13     | A-VT03   | All data valid test incremental load 2 | 7                    | 3                   | 3                 |

The `tls_id` field is mapped to `LOAD_TS_UTC` during loading. The `tls_Customer_load_id` field, which is intended for selecting data in the customer source, is a bitmask. It allows simulating the source as a `CSV` file and combining its contents in different scenarios.
The data itself in the `customerData` table looks like this:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | load_id | for_mask |
| -----: | :--------- | :------------ | :----------- | :-------------- | :-----: | :------- |
|   1001 | TV00001001 | Verity        | Terry        | 2025-01-01      |    1    |    0     |
|   1002 | TV00001002 | *NULL*        | *NULL*       | 2025-01-01      |    1    |    0     |
|   1002 | TV00001002 | Vivian        | Turner       | 2025-01-02      |    1    |    0     |
|   1003 | TV00001003 | *NULL*        | Tucker       | 2025-01-04      |    1    |    1     |
|   1003 | TV00001003 | V             | Tucker       | 2025-01-05      |    1    |    0     |
|   1003 | TV00001003 | Vishal        | Tucker       | 2025-01-13      |    2    |    0     |
|   1004 | TV00001004 | V             | T            | 2025-01-14      |    2    |    0     |
|   1004 | TV00001004 | Vivek         | T            | 2025-02-15      |    4    |    0     |
|   1004 | TV00001004 | Vivek         | Tripp        | 2025-02-16      |    4    |    0     |

Here `load_id` sets the bitmask of data blocks, and `for_mask` allows loading the set only for a specific loading bitmask.
For new test cases, it is necessary to define bitmasks:

| LOAD_TS_UTC | Block bitmask (value) | Loading bitmask (value) |
| ----------- | --------------------- | ----------------------- |
| 1           | 001(1)                | 001(1)                  |
| 2           | 010(2)                | 011(3)                  |
| 3           | 100(4)                | 111(7)                  |
| 20          | 00000001 000(8)       | 00000001 000(8)         |
| 21          | 00000010 000(16)      | 00000010 000(16)        |
| 22          | 00000100 000(32)      | 00000100 000(32)        |
| 23          | 00001000 000(64)      | 00001000 000(64)        |
| 24          | 00010000 000(128)     | 00010000 000(128)       |
| 25          | 00100000 000(256)     | 00100000 000(256)       |
| 26          | 01000000 000(512)     | 01000000 000(512)       |
| 27          | 10000000 000(1024)    | 10000000 000(1024)      |
| 28          | ...                   | 00000011 000(24)        |
| 29          | ...                   | 01010100 000(672)       |
| 30          | ...                   | 10101000 000(1344)      |

Scenarios 28-30 are combined. They use existing blocks and only have a loading bitmask.
Taking into account the new scenarios, we extend the `simTestLoadScenario` table:

| tls_id | tls_name | tls_description                                                                            | tls_Customer_load_id |
| ------ | -------- | ------------------------------------------------------------------------------------------ | -------------------- |
| 20     | C-IC20   | Customer invalid: Missing key values                                                       | 8                    |
| 21     | C-IC21   | Customer invalid: Duplicate correct rows                                                   | 16                   |
| 22     | C-IC22   | Customer invalid: Ambiguous dates                                                          | 32                   |
| 23     | C-IC23   | Customer invalid: Ambiguous dates, corrected data                                          | 64                   |
| 24     | C-IC24   | Customer invalid: Inferred members                                                         | 128                  |
| 25     | C-IC25   | Customer invalid: Inferred members, corrected data                                         | 256                  |
| 26     | C-IC26   | Customer invalid: Duplicate business keys                                                  | 512                  |
| 27     | C-IC27   | Customer invalid: Duplicate business keys, corrected data                                  | 1024                 |
| 28     | C-IC28   | Customer invalid: Combined: DLQ + duplicates (preload)                                     | 24                   |
| 29     | C-IC29   | Customer invalid: Combined: ambiguous dates + inferred + duplicate business keys           | 672                  |
| 30     | C-IC30   | Customer invalid: Combined: corrected ambiguous dates + inferred + duplicate business keys | 1344                 |

Since we extend the table only for customer testing, the fields `tls_Product_load_id`, `tls_Sales_load_id` are zero for all records and therefore omitted.
The data we have already created is inserted into `customerData` using bitmasks:

Scenario 1 case:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | load_id | for_mask |
| -----: | :--------- | :------------ | :----------- | :-------------- | :-----: | :------- |
| *NULL* | CI00001011 | Ida           | Cage         | 2025-01-02      |    8    |    0     |
|   1012 | *NULL*     | Ines          | Castor       | 2025-01-02      |    8    |    0     |
|   1013 | ''         | I             | Clover       | 2025-01-02      |    8    |    0     |

Scenario 5 case, corrected data:

| cst_id | cst_key    | cst_firstname | cst_lastname | cst_create_date | load_id | for_mask |
| -----: | :--------- | :------------ | :----------- | :-------------- | :-----: | :------- |
|   1018 | CI00001018 | Ingrid        | C            | 2025-01-02      |  1024   |    0     |
|   1018 | CI00001018 | Ingrid        | Callow       | 2025-01-03      |  1024   |    0     |
|   1020 | CI00001020 | Ivor          | C            | 2025-01-02      |  1024   |    0     |
|   1020 | CI00001020 | Ivor          | Crosby       | 2025-01-03      |  1024   |    0     |

Combined scenarios allow loading test data for multiple scenarios simultaneously. There are three such scenarios:

* `C-IC28`: loads scenarios 1 and 2 for duplicates and invalid keys, creates correct records to verify `UPSERT`.
* `C-IC29`: loads invalid data from scenarios 3, 4, 5.
* `C-IC30`: loads corrected data for scenarios 3, 4, 5.

The full code of scripts for populating `customerData` and `simTestLoadScenario` is available on GitHub.

### Testing with the Simulator

Now that the test scenarios are in place, we can verify the pipeline's operation using the simulator.

Scenario 10 is designed to clear the tables before testing and is triggered by the query `UPDATE simCurrentLoadScenario SET tls_id = 10;`. This update fires a trigger that clears the tables. The trigger must be modified to clear the additional tables of the complete pipeline:

```SQL
DROP TRIGGER IF EXISTS clear_raw_ref_when_tls_id_is_10;

CREATE TRIGGER clear_raw_ref_when_tls_id_is_10
AFTER UPDATE OF tls_id ON simCurrentLoadScenario
WHEN NEW.tls_id = 10 AND OLD.tls_id <> 10
BEGIN
  DELETE FROM rawProduct;
  DELETE FROM rawCustomer;
  DELETE FROM rawSales;
  DELETE FROM refProduct;
  DELETE FROM refCustomer;
  DELETE FROM refSales;
  
  DELETE FROM intCustomerAmb;
  DELETE FROM intCustomerInf;
  DELETE FROM intCustomerDupBk;
  DELETE FROM logCustomer;
END;
```

First, we verify the correct data using scenarios 1-3. The detailed steps are as follows:

* Scenario 1, initial load:
   * Execute `UPDATE simCurrentLoadScenario SET tls_id = 1;`.
   * Run the full pipeline.
   * Check the contents of the following tables:
     * `rawCustomer`
     * `refCustomer`
     * `intCustomerAmb`
     * `intCustomerInf`
     * `intCustomerDupBk`
     * `logCustomer`
   * Data should only be present in `rawCustomer` and `refCustomer`. All other tables must be empty.
* Scenario 2, first incremental load:
   * Execute `UPDATE simCurrentLoadScenario SET tls_id = 2;`.
   * Run the full pipeline.
   * Check the table contents similarly to Scenario 1.
* Scenario 3, second incremental load:
   * Execute `UPDATE simCurrentLoadScenario SET tls_id = 3;`.
   * Run the full pipeline.
   * Check the table contents similarly to Scenario 1.

After completing the verification, we clear the tables by executing `UPDATE simCurrentLoadScenario SET tls_id = 10;`.

Invalid data is tested in the same way, categorized by type of invalidity, by sequentially executing scenarios 20-27. In doing so, pairs of invalid data and their corresponding corrections are automatically verified in the order the scenarios are executed.

Upon completion of this testing phase, we clear the tables using the utility scenario 10, and then sequentially test the combined scenarios 28-30 in the same manner.

### Conclusions

We have explored the process of building a robust data pipeline for the "Customer" dimension within the Medallion architecture. A robust pipeline capable of handling invalid data is significantly more complex than the simple pipeline described earlier. The ability to process invalid data without crashing, combined with the capability to store these anomalies categorized by type, can be called pragmatism, and the entire pipeline - the Pragmatic Pipeline. The article's illustration features a marble sorting machine that distributes different marbles into separate trays; similarly, our pipeline sorts and routes incoming data. Despite this, it cannot fully clean the data on its own, as demonstrated by the case of duplicate business keys with different surrogate keys. For complete cleanup, an additional pipeline is required, which can be run less frequently. Using small test datasets and a data simulator greatly aids in debugging the algorithms.

Upgrading the pipeline to handle invalid data in the more complex "Product" dimension and in fact tables will be covered in a separate article.

## References

* Source code for this article: [DWH Step By Step Part 4](https://github.com/dyacc11/DWH-StepByStep/tree/main/Part_04)
