# DWH Step By Step: Part 4 - Making a Simple Pipeline Robust, Part 1

This repository contains the source code and materials for the fourth part of the "DWH Step By Step" article series. It is dedicated to making the pipeline **reliable** when data is **not clean**: implementing DLQ, ambiguous dates (AMB), inferred business keys (INF), duplicate business keys (DupBk), input-row deduplication, a single journal (`logCustomer`), and soft delete - all in a single SQLite database, with a data simulator for reproducible testing.

## Repository Structure

```mermaid
---
config:
  treeView:
    showIcons: true
---
treeView-beta
  Part_04/
    docs/
      Part04.md
    img/
    src/
      robust_customer_pipeline.sql
      robust_customer_sim_data.sql
      robust_customer_ddl.sql
      robust_customer_dwh.db
    README.md
```

### Directory and File Description

- **docs/** - Full article documentation in Markdown format, detailing the architectural decisions and step-by-step implementation.
- **img/** - Images used to illustrate the article.
- **src/** - Organized SQL scripts and a ready-to-use database for the Customer pipeline:
  - `robust_customer_dwh.db` - A ready-to-use SQLite database file containing the data simulator (from Part 2), the simple pipeline (Part 3), the Customer anomaly tables (`intCustomerAmb`, `intCustomerInf`, `intCustomerDupBk`), the journal (`logCustomer`), and the cleanup trigger. You can open it directly in any SQLite client to start testing immediately without running any scripts.
  - `robust_customer_ddl.sql` - The complete SQL script containing DDL for the Customer DWH objects (tables, unique indexes, cleanup trigger, and views). *Note: This script only creates the Customer DWH layer and assumes the simulator objects already exist.*
  - `robust_customer_sim_data.sql` - The SQL script that populates the simulator tables (`customerData`, `simTestLoadScenario`) with the Customer test scenarios 20-30 (DLQ, duplicates, AMB, INF, DupBk, combined).
  - `robust_customer_pipeline.sql` - The full Customer pipeline (ordered by execution): `dedupCustomer` -> `tfmCustomer` -> `intCustomerDupBk` -> `intCustomerInf` -> `intCustomerAmb` -> `refCustomer` (STG -> AMB -> INF -> DupBk) -> `logCustomer`.
- **README.md** - This file.

## Pipeline Setup and Testing Workflow

To test the reliable Customer pipeline (DLQ, AMB, INF, DupBk, dedup, log, soft delete), you have two options. The recommended approach is to use the pre-built database:

### Option 1: Use the Ready-Made Database (Recommended)
1. **Open the database**
   - Open the `robust_customer_dwh.db` file in your preferred SQLite client (e.g., DB Browser for SQLite, DBeaver, DataGrip, or via SQLite CLI). The data simulator, the simple pipeline, and the Customer anomaly objects are already included, so no additional setup is required.
2. **Test a Specific Scenario**
   - Update the active scenario in the singleton control table. For example, to test the DLQ scenario:
     ```sql
     UPDATE simCurrentLoadScenario SET tls_id = 20;
     ```
     Then run the Customer pipeline (`src/robust_customer_pipeline.sql`).
3. **Verify the Output**
   - Query the endpoint view in the "Gold" zone (only correct rows):
     ```sql
     SELECT * FROM dimCustomer;
     ```
   - Check the anomaly tables and the journal:
     ```sql
     SELECT * FROM intCustomerAmb;
     SELECT * FROM intCustomerInf;
     SELECT * FROM intCustomerDupBk;
     SELECT * FROM logCustomer;
     ```
1. **Test the Full Sequence (20-27)**
   - Run scenarios **sequentially**: `20 -> 21 -> 22 -> 23 -> 24 -> 25 -> 26 -> 27`. The order **automatically** checks the "invalid -> corrected" pairs (22/23, 24/25, 26/27); 20 and 21 have no pairs.
   - Use the reserved clear scenario (`tls_id = 10`) to trigger the `AFTER UPDATE` cleanup trigger, which instantly wipes the Customer tables (`rawCustomer`, `refCustomer`, `intCustomerAmb`, `intCustomerInf`, `intCustomerDupBk`, `logCustomer`), allowing you to reset the target state before running a full test cycle again.
1. **Test Combined Scenarios (28-30)**
   - After clearing, run **sequentially**: `28 -> 29 -> 30`.

### Option 2: Reproduce from Scratch (Optional)
If you want to build the pipeline manually to study the code execution flow:
1. Create a new, empty SQLite database.
2. Execute the `data_simulator.sql` script from [Part 2](../Part_02/) of this series to create and populate the underlying simulator tables and views.
3. Execute the `simple_dwh_ddl.sql` script from [Part 3](../Part_03/) to create the simple DWH layer (Product, Customer, Sales).
4. Execute `src/robust_customer_ddl.sql` to add the Customer anomaly tables (`intCustomerAmb`, `intCustomerInf`, `intCustomerDupBk`), the journal (`logCustomer`), and the extended cleanup trigger.
5. Execute `src/robust_customer_sim_data.sql` to populate the simulator with the Customer test scenarios 20-30.
6. Proceed with steps 2-5 from Option 1 to verify the results, running `src/robust_customer_pipeline.sql` for each scenario.

## Full Documentation

The complete article with detailed explanations, SQL code, field mapping tables, and pipeline diagrams is available at:

**[docs/Part04.md](./docs/Part04.md)**

## Related Links

- **Part 1 of this series:** [DWH Step By Step: Part 1 - Data Correction and Generation](../Part_01/README.md)
- **Part 2 of this series:** [DWH Step By Step: Part 2 - Data Simulation and Small Test Datasets](../Part_02/README.md)
- **Part 3 of this series:** [DWH Step By Step: Part 3 - A Simple Data Pipeline](../Part_03/README.md)
- Original project by Baraa Khatib Salkini: [sql-data-warehouse-project](https://github.com/DataWithBaraa/sql-data-warehouse-project)

---

*This material is part of a practical guide on building a Data Warehouse and its ETL pipelines, progressing from foundational concepts to advanced, production-ready implementations.*
