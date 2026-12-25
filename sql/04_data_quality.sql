/* =============================================================================
   04_data_quality.sql
   Automated data quality tests across RAW -> STAGING -> ANALYTICS.

   Each test counts failing rows and compares the failure rate with a
   threshold. Results are appended to ANALYTICS.DQ_TEST_RESULTS so you keep a
   history across runs.

   severity = 'error' -> the pipeline is wrong; the final block raises an
                         exception so a scheduled run would fail loudly.
   severity = 'warn'  -> known source-data limitations worth tracking
                         (e.g. missing coordinates), reported but not fatal.
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.ANALYTICS;

CREATE TABLE IF NOT EXISTS DQ_TEST_RESULTS (
    run_at          TIMESTAMP_LTZ,
    test_name       VARCHAR,
    layer           VARCHAR,
    severity        VARCHAR,
    failing_rows    NUMBER,
    total_rows      NUMBER,
    failing_pct     FLOAT,
    threshold_pct   FLOAT,
    status          VARCHAR,
    description     VARCHAR
);

INSERT INTO DQ_TEST_RESULTS (
    run_at, test_name, layer, severity, failing_rows, total_rows,
    failing_pct, threshold_pct, status, description
)
WITH checks AS (

    -- ---------------- RAW ----------------
    SELECT 'raw_duplicate_collision_ids' AS test_name, 'RAW' AS layer, 'warn' AS severity,
           COUNT(*) - COUNT(DISTINCT collision_id) AS failing_rows, COUNT(*) AS total_rows,
           1.0 AS threshold_pct,
           'Rows that repeat a collision_id (removed in staging)' AS description
    FROM ROAD_SAFETY.RAW.COLLISIONS

    -- ---------------- STAGING ----------------
    UNION ALL
    SELECT 'stg_collision_id_not_null', 'STAGING', 'error',
           COUNT_IF(collision_id IS NULL), COUNT(*), 0,
           'collision_id missing or blank'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_collision_id_unique', 'STAGING', 'error',
           COUNT(collision_id) - COUNT(DISTINCT collision_id), COUNT(*), 0,
           'collision_id must be unique after de-duplication'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_crash_date_parsed', 'STAGING', 'error',
           COUNT_IF(crash_date IS NULL), COUNT(*), 0,
           'crash_date could not be parsed as YYYY-MM-DD'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_crash_date_not_in_future', 'STAGING', 'error',
           COUNT_IF(crash_date > CURRENT_DATE()), COUNT(*), 0,
           'crash_date later than today'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_crash_time_parsed', 'STAGING', 'warn',
           COUNT_IF(crash_time IS NULL), COUNT(*), 0.5,
           'crash_time could not be parsed as HH24:MI'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_casualty_counts_non_negative', 'STAGING', 'error',
           COUNT_IF(LEAST(persons_injured, persons_killed, pedestrians_injured, pedestrians_killed,
                          cyclists_injured, cyclists_killed, motorists_injured, motorists_killed) < 0),
           COUNT(*), 0,
           'Injury and death counts must be >= 0'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_injured_total_matches_parts', 'STAGING', 'warn',
           COUNT_IF(persons_injured <> pedestrians_injured + cyclists_injured + motorists_injured),
           COUNT(*), 2.0,
           'persons_injured should equal pedestrians + cyclists + motorists injured'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_killed_total_matches_parts', 'STAGING', 'warn',
           COUNT_IF(persons_killed <> pedestrians_killed + cyclists_killed + motorists_killed),
           COUNT(*), 1.0,
           'persons_killed should equal pedestrians + cyclists + motorists killed'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_valid_location_coverage', 'STAGING', 'warn',
           COUNT_IF(NOT has_valid_location), COUNT(*), 15.0,
           'Share of crashes without usable coordinates (excluded from hotspot analysis)'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    UNION ALL
    SELECT 'stg_borough_coverage_after_imputation', 'STAGING', 'warn',
           COUNT_IF(borough IS NULL), COUNT(*), 15.0,
           'Share of crashes still without a borough after H3 imputation'
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS

    -- ---------------- ANALYTICS ----------------
    UNION ALL
    SELECT 'fct_reconciles_with_raw', 'ANALYTICS', 'error',
           ABS(r.n - f.n), r.n, 0,
           'Distinct valid collisions in RAW must equal rows in FCT_CRASHES'
    FROM (SELECT COUNT(DISTINCT LOWER(TRIM(collision_id))) AS n
          FROM ROAD_SAFETY.RAW.COLLISIONS
          WHERE NULLIF(TRIM(collision_id), '') IS NOT NULL
            AND TRY_TO_DATE(crash_date, 'YYYY-MM-DD') IS NOT NULL) r,
         (SELECT COUNT(*) AS n FROM FCT_CRASHES) f

    UNION ALL
    SELECT 'fct_vehicles_reference_crashes', 'ANALYTICS', 'error',
           COUNT_IF(c.collision_id IS NULL), COUNT(*), 0,
           'Every vehicle row must belong to a crash in FCT_CRASHES'
    FROM FCT_CRASH_VEHICLES v
    LEFT JOIN FCT_CRASHES c ON c.collision_id = v.collision_id

    UNION ALL
    SELECT 'fct_vehicle_category_mapped', 'ANALYTICS', 'warn',
           COUNT_IF(vehicle_category = 'Other / unknown'), COUNT_IF(vehicle_type_raw IS NOT NULL), 5.0,
           'Free-text vehicle types the VEHICLE_CATEGORY rules do not recognize'
    FROM FCT_CRASH_VEHICLES

    UNION ALL
    SELECT 'fct_factor_group_mapped', 'ANALYTICS', 'warn',
           COUNT_IF(factor_group = 'Other'), COUNT_IF(factor_group IS NOT NULL), 10.0,
           'Specified contributing factors that fall into the catch-all Other group'
    FROM FCT_CRASH_VEHICLES

    UNION ALL
    SELECT 'dim_date_covers_all_crashes', 'ANALYTICS', 'error',
           COUNT_IF(d.date_day IS NULL), COUNT(*), 0,
           'Every crash_date must exist in DIM_DATE'
    FROM FCT_CRASHES c
    LEFT JOIN DIM_DATE d ON d.date_day = c.crash_date

    UNION ALL
    SELECT 'data_freshness', 'ANALYTICS', 'warn',
           IFF(DATEDIFF(day, MAX(crash_date), CURRENT_DATE()) > 60, 1, 0), 1, 0,
           'Fails if the newest crash is more than 60 days old (re-download the data)'
    FROM FCT_CRASHES
)
SELECT
    CURRENT_TIMESTAMP(),
    test_name,
    layer,
    severity,
    failing_rows,
    total_rows,
    ROUND(100 * DIV0(failing_rows, total_rows), 3)                      AS failing_pct,
    threshold_pct,
    IFF(100 * DIV0(failing_rows, total_rows) <= threshold_pct, 'PASS', 'FAIL') AS status,
    description
FROM checks;

-- Results of this run
SELECT test_name, layer, severity, status, failing_rows, total_rows, failing_pct, threshold_pct, description
FROM DQ_TEST_RESULTS
WHERE run_at = (SELECT MAX(run_at) FROM DQ_TEST_RESULTS)
ORDER BY status, severity, layer, test_name;

-- If a warn test on vehicle categories fails, this shows what to add to VEHICLE_CATEGORY:
SELECT UPPER(vehicle_type_raw) AS unmapped_vehicle_type, COUNT(*) AS vehicles
FROM FCT_CRASH_VEHICLES
WHERE vehicle_category = 'Other / unknown'
GROUP BY 1
ORDER BY 2 DESC
LIMIT 25;

-- Fail loudly if any error-level test failed.
EXECUTE IMMEDIATE $$
DECLARE
    failed_errors INTEGER;
    dq_failure EXCEPTION (-20001, 'Error-level data quality tests failed. See ROAD_SAFETY.ANALYTICS.DQ_TEST_RESULTS.');
BEGIN
    SELECT COUNT(*) INTO :failed_errors
    FROM ROAD_SAFETY.ANALYTICS.DQ_TEST_RESULTS
    WHERE run_at = (SELECT MAX(run_at) FROM ROAD_SAFETY.ANALYTICS.DQ_TEST_RESULTS)
      AND severity = 'error'
      AND status = 'FAIL';
    IF (failed_errors > 0) THEN
        RAISE dq_failure;
    END IF;
    RETURN 'All error-level data quality tests passed.';
END;
$$;
