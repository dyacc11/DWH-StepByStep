# DWH Step By Step

A practical guide on building a Data Warehouse and its ETL pipelines, progressing from foundational concepts to advanced implementations.

## About the Project

This repository accompanies a series of articles that walk you through the complete process of designing, building, and populating a Data Warehouse - starting from a simple schema and gradually moving to more complex architectures.

Each part of the series focuses on a specific aspect of DWH development, such as data modeling, ETL pipeline implementation, data quality profiling, test dataset generation, and SCD handling.

## Repository Structure

```mermaid
---
config:
  treeView:
    showIcons: true
---
treeView-beta
  DWH_StepByStep/
    Part_01/
    Part_02/
    Part_03/
    Part_04/
    README.md
    LICENSE
```

## Parts

- **[Part 1: Data Correction and Generation](./Part_01/)** - Profiling source data, fixing quality issues, and generating consistent test datasets for a simple DWH schema.
- **[Part 2: Data Simulation and Small Test Datasets](./Part_02/)** - Building a SQL-based data simulator using bitmasks and views to easily manage, test, and debug initial and incremental (SCD Type 1 & 2) ETL loads on small, visually verifiable datasets.
- **[Part 3: A Simple Data Pipeline](./Part_03/)** - Building the medallion architecture in a single SQLite database: implementing Bronze, Silver, and Gold zones with `UPSERT`/`HDIFF`/`HKEY` change tracking and a dependency-aware load pipeline.
- **[Part 4: Making a Simple Pipeline Robust, Part 1](./Part_04/)** - Making the Customer pipeline reliable when data is not clean: implementing DLQ, ambiguous dates (AMB), inferred business keys (INF), duplicate business keys (DupBk), input-row deduplication, a single journal (`logCustomer`), and soft delete, with a data simulator for scenarios 20-30.

## Getting Started

Each part of the series is self-contained and includes its own `README.md` with detailed instructions and ready-to-use assets.

**To begin with Part 1:**
1. Navigate to the **[Part_01](./Part_01/)** directory.
2. Follow the instructions in its `README.md`.
3. Read the full article at **[Part_01/docs/Part01.md](./Part_01/docs/Part01.md)**.

**To proceed to Part 2:**
1. Navigate to the **[Part_02](./Part_02/)** directory.
2. Follow the instructions in its `README.md` (includes a ready-to-use SQLite database for immediate testing).
3. Read the full article at **[Part_02/docs/Part02.md](./Part_02/docs/Part02.md)**.

**To proceed to Part 3:**
1. Navigate to the **[Part_03](./Part_03/)** directory.
2. Follow the instructions in its `README.md` (includes a ready-to-use SQLite database with the simulator and all DWH zones).
3. Read the full article at **[Part_03/docs/Part03.md](./Part_03/docs/Part03.md)**.

**To proceed to Part 4:**
1. Navigate to the **[Part_04](./Part_04/)** directory.
2. Follow the instructions in its `README.md` (includes a ready-to-use SQLite database with the simulator, the simple pipeline, and the Customer anomaly objects).
3. Read the full article at **[Part_04/docs/Part04.md](./Part_04/docs/Part04.md)**.

## License

This project is distributed under the MIT License. See the [LICENSE](LICENSE) file for details.

## Acknowledgments

- Inspiration: [Pragmatic data platform](https://github.com/pragmatic-data/pragmatic-data-platform)

---

*This material is part of a practical guide on building a Data Warehouse and its ETL pipelines, progressing from foundational concepts to advanced implementations.*
