# Where NYC Streets Hurt People: Road Safety Analysis in Snowflake

An end-to-end analytics project on New York City's police-reported motor vehicle collisions. It loads the raw data, cleans and models it, tests its quality, and analyzes it in **Snowflake**. A **Snowpark** model separates truly dangerous locations from ones that just had an unlucky year, and a **Streamlit in Snowflake** dashboard tells city traffic engineers where to act first.

> **The problem:** New York has pursued *Vision Zero*, the goal of eliminating traffic deaths and serious injuries, since 2014. Yet thousands of people are still injured on its streets every year. Safety budgets are limited, so the real question is *where, when and why* to intervene first. Ranking intersections by raw crash counts is the usual approach, but it chases random noise. This project builds a statistically sound priority list.

![Streamlit dashboard: filters, headline numbers and the injury-crash heatmap](docs/images/dashboard.png)

---

## Questions answered

| # | Question | Where |
|---|----------|-------|
| 1 | Are injuries and deaths going up or down? | `05_analysis.sql` Q1, dashboard *Trend* |
| 2 | Who gets hurt, and who is most likely to die when hurt? | Q2 |
| 3 | When are crashes most frequent, and when are they most deadly? | Q3–Q4, dashboard *When* |
| 4 | Which boroughs carry the highest burden per resident? | Q5 |
| 5 | What behaviors cause injury crashes? | Q6, dashboard *Why* |
| 6 | Which vehicle types are most deadly to pedestrians? Is e-micromobility a growing risk? | Q7–Q8 |
| 7 | **Where should the city act first?** | Snowpark model, Q11, dashboard *Where to act* |

## Key findings

*Data: 894,711 NYPD-reported crashes from January 2019 to December 2026. Unless noted, figures cover the last three complete years, 2023–2025. Query numbers refer to `sql/05_analysis.sql`.*

- **Deaths are falling, but not for pedestrians.** Traffic deaths fell from a peak of 297 in 2021 to 230 in 2025, the lowest of the seven years and 14% below 2024. Most of the drop came from motorists (139 deaths in 2020, 67 in 2025). Pedestrian deaths barely moved: 131 in 2019, 119 in 2025. (Q1)
- **Pedestrians are 18.5% of people injured but 49% of people killed.** An injured pedestrian is 4.5× as likely to die as an injured motorist (12.6 vs 2.8 deaths per 1,000 injuries). (Q2)
- **Late nights and weekends are when crashes turn deadly.** Crashes peak at 5 p.m., but a crash at 3 a.m. is about 4× as likely to be fatal (7.3 vs 1.7 fatal crashes per 1,000). Weekend crashes are a third more likely to be fatal than weekday ones (3.48 vs 2.61 per 1,000), and weekend early mornings (1–4 a.m.) see two to three times as many injury crashes as weekday early mornings. (Q3, Q4, Q10)
- **Driver behavior is behind most injury crashes.** Where police recorded a cause, 85% of injury crashes cite driver behavior. Distraction is the most common cause (33,247 injury crashes), but speeding is the deadliest: 8.4 fatal crashes per 1,000, 5.6× the rate for distraction, and 16% of all fatal crashes. Running red lights and stop signs is nearly as deadly (8.0 per 1,000). (Q6)
- **Trucks are the deadliest vehicles for pedestrians.** In single-vehicle crashes that hit a pedestrian, trucks and vans kill at 6.6× the rate of cars (43.8 vs 6.6 deaths per 1,000 crashes), and SUVs at 2×. Trucks were in 5.5% of these crashes but caused 22% of the pedestrian deaths. (Q7)
- **E-bike and e-scooter crashes rose more than sevenfold, then eased, but deaths didn't.** Crashes involving them grew from 836 in 2019 to a peak of 6,331 in 2023, then fell 23% to 4,890 in 2025. Deaths stayed near the peak: 41 in 2025 vs 43 in 2023. (Q8)
- **The burden differs by borough.** Queens (2.98) and the Bronx (2.87) have the most traffic deaths per 100,000 residents. Manhattan has the fewest overall (2.46) but the most pedestrian and cyclist deaths per resident (1.65). (Q5)
- **Where to act first.** The Empirical Bayes model's #1 priority is **Eastern Pkwy & Utica Ave in Brooklyn**: 106 injury crashes and 46 pedestrians and cyclists injured over 36 months, with injury crashes more than doubling in the latest year (trend ratio 2.18). Of the top 25 locations, 15 are in Manhattan, 7 in Brooklyn, 2 in the Bronx and 1 in Queens. (Q11)

**Recommendation:** Start with the 25 Tier 1 locations, beginning with Eastern Pkwy & Utica Ave, and design those fixes around pedestrians, who account for half of all traffic deaths. Target speeding and red-light running at night and on weekends, when a crash is most likely to kill. And prioritize truck safety, such as side guards and safer truck routes, because trucks are by far the deadliest vehicles for people on foot.

## Dashboard

The Streamlit in Snowflake dashboard (`streamlit/streamlit_app.py`) filters by year, borough and road user.

| When crashes turn deadly | Why they happen | Where to act first |
|---|---|---|
| ![Heatmap of injury crashes by hour and day, and fatal crashes per 1,000 by hour](docs/images/dashboard_when.png) | ![Contributing factor groups ranked by fatal crashes](docs/images/dashboard_why.png) | ![Map of the top Empirical Bayes priority locations](docs/images/dashboard_map.png) |

---

## Architecture

```mermaid
flowchart LR
    A[NYC Open Data API<br/>h9gi-nx95] -->|download_collisions.py| B[collisions.csv.gz]
    B -->|upload| C[(Stage<br/>RAW.COLLISIONS_STAGE)]
    C -->|COPY INTO| D[RAW.COLLISIONS<br/>all text + lineage]
    D -->|02_staging.sql<br/>type, clean, dedupe, impute| E[STAGING.STG_COLLISIONS]
    E -->|03_model.sql| F[ANALYTICS<br/>FCT_CRASHES · FCT_CRASH_VEHICLES<br/>BRIDGE_CRASH_FACTOR_GROUP · DIM_DATE]
    F -->|04_data_quality.sql| G[DQ_TEST_RESULTS]
    F -->|SCORE_HOTSPOTS proc<br/>Snowpark + Empirical Bayes| H[HOTSPOT_PRIORITY]
    F --> I[Streamlit dashboard]
    H --> I
```

**Data model (ANALYTICS schema)**

| Table | Grain | Purpose |
|-------|-------|---------|
| `FCT_CRASHES` | one row per crash | time, place (incl. H3 cell), casualties by road user, primary factor |
| `FCT_CRASH_VEHICLES` | one row per vehicle | vehicle category and contributing factor for each of up to 5 vehicles |
| `BRIDGE_CRASH_FACTOR_GROUP` | crash × factor group | crash-level factor analysis without double counting casualties |
| `DIM_DATE` | one row per day | per-day rates, weekday/weekend |
| `REF_BOROUGH_POPULATION` | borough | per-capita rates (2020 Census) |
| `HOTSPOT_PRIORITY` | H3 resolution-9 cell (~0.1 km²) | Empirical Bayes priority score, rank and tier |
| `DQ_TEST_RESULTS` | test × run | data quality history |

## Repository layout

```
├── scripts/download_collisions.py   # extract: NYC Open Data → data/collisions.csv.gz (stdlib only)
├── scripts/build_risk_score_sql.py  # regenerates sql/06_risk_score.sql from python/risk_score.py
├── sql/
│   ├── 00_setup.sql                 # warehouse, database, schemas, credit guardrail
│   ├── 01_load_raw.sql              # stage + COPY INTO RAW
│   ├── 02_staging.sql               # cleaning UDFs + STG_COLLISIONS
│   ├── 03_model.sql                 # star schema
│   ├── 04_data_quality.sql          # 17 automated tests, fails loudly on errors
│   ├── 05_analysis.sql              # the analysis (Q1–Q11)
│   ├── 06_risk_score.sql            # runs risk_score.py as a stored procedure (generated)
│   └── 99_teardown.sql
├── python/risk_score.py             # Snowpark + Empirical Bayes hotspot model
├── streamlit/streamlit_app.py       # Streamlit in Snowflake dashboard
└── tests/                           # pytest unit tests for the Python logic
```

---

## How to run it (about 45 minutes, free)

Everything runs on a [Snowflake 30-day trial](https://signup.snowflake.com/) with no credit card. The full project uses **under 3 credits** of the trial's free usage, and a resource monitor stops the warehouse at 10.

**1. Download the data** (on your computer, Python 3.9+, no installs):

```bash
python scripts/download_collisions.py              # crashes since 2019-01-01, ~10 minutes
```

This writes `data/collisions.csv.gz`. Trial accounts can't call external URLs, which is why this step runs locally. If the API is slow, export the CSV from the [dataset page](https://data.cityofnewyork.us/Public-Safety/Motor-Vehicle-Collisions-Crashes/h9gi-nx95) and run `python scripts/download_collisions.py --input path/to/export.csv` instead.

**2. Set up Snowflake.** In Snowsight, open a SQL worksheet and run `sql/00_setup.sql`.

**3. Load.** Run `sql/01_load_raw.sql` up to `LIST @COLLISIONS_STAGE`. Then upload the file in **Data → Databases → ROAD_SAFETY → RAW → Stages → COLLISIONS_STAGE → + Files**, and run the rest of the script.

**4. Transform and test.** Run `02_staging.sql`, `03_model.sql`, then `04_data_quality.sql`. The last script ends with `All error-level data quality tests passed.` A `warn` failure points to a known source-data limitation, not a bug. Read its description.

**5. Score hotspots with Snowpark.** Run `sql/06_risk_score.sql` with **Run All**. It wraps `python/risk_score.py` in a Python stored procedure, `SCORE_HOTSPOTS()`, and calls it. The top 25 priority locations appear in the results, and the full ranking is saved as `HOTSPOT_PRIORITY`.

**6. Analyze.** Run the queries in `05_analysis.sql` one at a time and fill in **Key findings** above.

**7. Dashboard.** Open **Projects → Streamlit → + Streamlit App** and set database `ROAD_SAFETY`, schema `ANALYTICS`, warehouse `ROAD_SAFETY_WH`. Replace the sample code with `streamlit/streamlit_app.py` and click **Run**. Take a screenshot for the README.

**8. Clean up** when you're done: `sql/99_teardown.sql`.

Run the Python unit tests locally with `pip install -r requirements.txt && pytest -q`.

---

## Methods

### Cleaning (`02_staging.sql`)
- **Land raw, type later.** Every field loads as text with lineage columns (`_source_file`, `_source_row`, `_loaded_at`). A malformed value can't break the load, and `TRY_` casts turn bad values into NULLs that the tests count.
- **De-duplication** on `collision_id`, keeping the latest load.
- **Invalid coordinates.** Rows at 0,0 or outside the city are set to missing (`HAS_VALID_LOCATION`).
- **Street names** are normalized. Intersections are labeled in alphabetical order, so *A & B* and *B & A* are the same place.
- **Borough imputation.** Many crashes have coordinates but no borough. The missing borough is filled from the most common reported borough in the same H3 cell, and `BOROUGH_SOURCE` flags every imputed value.
- **Reusable SQL UDFs** do the categorization: `CLEAN_FACTOR`, `FACTOR_GROUP` (about 60 police factors → 10 actionable groups) and `VEHICLE_CATEGORY` (hundreds of free-text vehicle types → 11 categories, including e-bikes and e-scooters).

### Data quality (`04_data_quality.sql`)
The script runs 17 tests across the three layers: uniqueness, nulls, parse failures, future dates, non-negative counts, total-vs-parts consistency, location and borough coverage, RAW ↔ FACT reconciliation, referential integrity, mapping coverage of the UDFs, and data freshness. Results are kept in `DQ_TEST_RESULTS`. If any `error`-level test fails, the script raises an exception, so a scheduled run would fail instead of publishing bad numbers.

### Hotspot model (`python/risk_score.py`)
Raw crash counts are noisy. A location with an unusually bad year usually looks better the next year even if nothing changes (*regression to the mean*), so ranking by raw counts wastes money on false positives. The model uses the **Empirical Bayes method** from the Highway Safety Manual:

1. Snowpark aggregates the last 36 complete months into H3 hexagons at resolution 9. This runs inside Snowflake.
2. Within each borough, a Poisson-gamma model is fitted by the method of moments. Each cell's count is then shrunk toward the borough mean, and noisier counts are shrunk more: `EB = (count + a) / (1 + b)`, with `a = m²/v` and `b = m/v`.
3. The priority score combines EB pedestrian and cyclist injuries (50%), EB injury crashes (35%) and the 12-month trend (15%). Tier 1 is the top 1% of cells, Tier 2 the next 4%, and Tier 3 the next 15%.

The unit tests (`tests/test_risk_score.py`) check on simulated data that the EB estimates track the true underlying risk better than raw counts.

## Limitations
- The data covers police-reported crashes only, so minor crashes are under-reported.
- There is **no traffic volume (exposure) data**, so rates are per crash or per resident, not per vehicle-mile. A busy avenue will rank high partly because it is busy. Adding NYC DOT traffic counts would be the next improvement.
- Contributing factors are the reporting officer's judgment, and "Unspecified" is common.
- The dataset does not separate serious injuries from minor ones.
- The most recent weeks are incomplete because records are still being added. The analysis uses complete years, and the model uses complete months.
- **Compare injuries and deaths over time, not total crashes.** Reported crashes fell from 211,487 in 2019 to 85,559 in 2025, but the share involving an injury doubled (21% to 44%). That suggests fewer minor crashes are being reported, not that streets became that much safer.
- Street names mix abbreviations ("Chrystie Street" vs "Chrystie St"), so the raw intersection ranking (Q9) can split one intersection into two. The Empirical Bayes model groups crashes by map location (H3 cells), so it isn't affected.
- 19% of fatal crashes cite a factor in the catch-all "Other" group, so the factor analysis covers most but not all deaths.

## Next steps
- Schedule the pipeline with **Snowflake Tasks** and rebuild the staging and model layers as **Dynamic Tables** for incremental refresh.
- Add NYC DOT traffic volumes to model crash rates instead of counts.
- Before/after evaluation: did Vision Zero street redesigns reduce EB-expected injuries?
- Port the SQL models to **dbt** for lineage and documentation.

## Data source
NYC Open Data, [Motor Vehicle Collisions - Crashes](https://data.cityofnewyork.us/Public-Safety/Motor-Vehicle-Collisions-Crashes/h9gi-nx95) (NYPD). Borough population: U.S. Census Bureau, 2020 Decennial Census.
