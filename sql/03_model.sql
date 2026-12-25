/* =============================================================================
   03_model.sql
   Builds the analytics layer (a small star schema):

     FCT_CRASHES               one row per crash (the main fact table)
     FCT_CRASH_VEHICLES        one row per vehicle in a crash, with its
                               vehicle category and contributing factor
     BRIDGE_CRASH_FACTOR_GROUP one row per (crash, factor group) cited
     DIM_DATE                  calendar, for per-day rates
     REF_BOROUGH_POPULATION    2020 Census population, for per-capita rates
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.ANALYTICS;

-- -----------------------------------------------------------------------------
-- FCT_CRASHES
-- -----------------------------------------------------------------------------
-- No CLUSTER BY: at ~1M rows Snowflake's natural micro-partitioning is enough,
-- and automatic clustering would spend credits in the background.
CREATE OR REPLACE TABLE FCT_CRASHES
COMMENT = 'One row per NYC police-reported motor vehicle collision'
AS
SELECT
    collision_id,
    crash_date,
    crash_time,
    crash_year,
    crash_month,
    day_of_week,
    day_name,
    crash_hour,
    borough,
    borough_source,
    zip_code,
    has_valid_location,
    latitude,
    longitude,
    h3_cell_r9,
    on_street,
    cross_street,
    off_street,
    is_intersection,
    location_name,
    persons_injured,
    persons_killed,
    pedestrians_injured,
    pedestrians_killed,
    cyclists_injured,
    cyclists_killed,
    motorists_injured,
    motorists_killed,
    vulnerable_injured,
    vulnerable_killed,
    is_injury_crash,
    is_fatal_crash,
    vehicle_count,
    ROAD_SAFETY.STAGING.CLEAN_FACTOR(contributing_factor_vehicle_1)                                   AS primary_factor,
    ROAD_SAFETY.STAGING.FACTOR_GROUP(ROAD_SAFETY.STAGING.CLEAN_FACTOR(contributing_factor_vehicle_1)) AS primary_factor_group
FROM ROAD_SAFETY.STAGING.STG_COLLISIONS
WHERE collision_id IS NOT NULL
  AND crash_date   IS NOT NULL;

-- -----------------------------------------------------------------------------
-- FCT_CRASH_VEHICLES: unpivot the five vehicle slots into rows
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE FCT_CRASH_VEHICLES
COMMENT = 'One row per vehicle involved in a crash (up to 5 per crash)'
AS
WITH slots AS (
    SELECT
        s.collision_id,
        v.index + 1                           AS vehicle_seq,
        v.value:vehicle_type::VARCHAR         AS vehicle_type_raw,
        v.value:factor::VARCHAR               AS contributing_factor_raw
    FROM ROAD_SAFETY.STAGING.STG_COLLISIONS s,
    LATERAL FLATTEN(INPUT => ARRAY_CONSTRUCT(
        OBJECT_CONSTRUCT('vehicle_type', s.vehicle_type_code_1, 'factor', s.contributing_factor_vehicle_1),
        OBJECT_CONSTRUCT('vehicle_type', s.vehicle_type_code_2, 'factor', s.contributing_factor_vehicle_2),
        OBJECT_CONSTRUCT('vehicle_type', s.vehicle_type_code_3, 'factor', s.contributing_factor_vehicle_3),
        OBJECT_CONSTRUCT('vehicle_type', s.vehicle_type_code_4, 'factor', s.contributing_factor_vehicle_4),
        OBJECT_CONSTRUCT('vehicle_type', s.vehicle_type_code_5, 'factor', s.contributing_factor_vehicle_5)
    )) v
)
SELECT
    sl.collision_id,
    sl.vehicle_seq,
    sl.vehicle_type_raw,
    ROAD_SAFETY.STAGING.VEHICLE_CATEGORY(sl.vehicle_type_raw)                                   AS vehicle_category,
    sl.contributing_factor_raw,
    ROAD_SAFETY.STAGING.CLEAN_FACTOR(sl.contributing_factor_raw)                                AS contributing_factor,
    ROAD_SAFETY.STAGING.FACTOR_GROUP(ROAD_SAFETY.STAGING.CLEAN_FACTOR(sl.contributing_factor_raw)) AS factor_group
FROM slots sl
JOIN FCT_CRASHES c
    ON c.collision_id = sl.collision_id
WHERE sl.vehicle_type_raw IS NOT NULL
   OR sl.contributing_factor_raw IS NOT NULL;

-- -----------------------------------------------------------------------------
-- BRIDGE_CRASH_FACTOR_GROUP
-- A crash can cite several factor groups, so it is counted once in each.
-- Percentages across groups can therefore add up to more than 100%.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE BRIDGE_CRASH_FACTOR_GROUP
COMMENT = 'Distinct (crash, factor group) pairs for crash-level factor analysis'
AS
SELECT DISTINCT
    collision_id,
    factor_group,
    factor_group IN (
        'Distraction', 'Impairment / fatigue / medical', 'Speeding / aggressive driving',
        'Failure to yield', 'Disregarded traffic control', 'Following too closely', 'Improper maneuver'
    ) AS is_driver_behavior
FROM FCT_CRASH_VEHICLES
WHERE factor_group IS NOT NULL;

-- -----------------------------------------------------------------------------
-- DIM_DATE
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE DIM_DATE
COMMENT = 'One row per calendar day covered by the crash data'
AS
WITH bounds AS (
    SELECT MIN(crash_date) AS first_day, MAX(crash_date) AS last_day
    FROM FCT_CRASHES
),
days AS (
    SELECT DATEADD(day, ROW_NUMBER() OVER (ORDER BY SEQ4()) - 1, b.first_day) AS date_day
    FROM TABLE(GENERATOR(ROWCOUNT => 12000)), bounds b
)
SELECT
    d.date_day,
    YEAR(d.date_day)                      AS year,
    MONTH(d.date_day)                     AS month,
    DATE_TRUNC('month', d.date_day)       AS month_start,
    DAYOFWEEKISO(d.date_day)              AS day_of_week,
    DAYNAME(d.date_day)                   AS day_name,
    DAYOFWEEKISO(d.date_day) >= 6         AS is_weekend
FROM days d, bounds b
WHERE d.date_day <= b.last_day;

-- -----------------------------------------------------------------------------
-- REF_BOROUGH_POPULATION (2020 Decennial Census)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE REF_BOROUGH_POPULATION (
    borough        VARCHAR,
    population     NUMBER,
    census_year    NUMBER
)
COMMENT = 'Borough population, 2020 Decennial Census (U.S. Census Bureau)';

INSERT INTO REF_BOROUGH_POPULATION VALUES
    ('BRONX',         1472654, 2020),
    ('BROOKLYN',      2736074, 2020),
    ('MANHATTAN',     1694251, 2020),
    ('QUEENS',        2405464, 2020),
    ('STATEN ISLAND',  495747, 2020);

-- Quick look at what was built
SELECT 'FCT_CRASHES' AS table_name, COUNT(*) AS row_count FROM FCT_CRASHES
UNION ALL SELECT 'FCT_CRASH_VEHICLES',        COUNT(*) FROM FCT_CRASH_VEHICLES
UNION ALL SELECT 'BRIDGE_CRASH_FACTOR_GROUP', COUNT(*) FROM BRIDGE_CRASH_FACTOR_GROUP
UNION ALL SELECT 'DIM_DATE',                  COUNT(*) FROM DIM_DATE
UNION ALL SELECT 'REF_BOROUGH_POPULATION',    COUNT(*) FROM REF_BOROUGH_POPULATION;
