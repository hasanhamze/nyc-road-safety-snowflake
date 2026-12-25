/* =============================================================================
   02_staging.sql
   RAW.COLLISIONS (text) -> STAGING.STG_COLLISIONS (typed, cleaned, one row
   per collision).

   Cleaning decisions (each is checked in 04_data_quality.sql):
     1. De-duplicate on collision_id, keeping the most recently loaded row.
     2. Cast every field with TRY_ functions so a bad value becomes NULL
        instead of failing the whole build.
     3. Coordinates outside a box around NYC (including the many 0,0 rows)
        are treated as missing.
     4. Street names are trimmed, single-spaced and title-cased, and
        intersections are labeled in alphabetical order, so that
        "Broadway & W 42 St" and "W 42 St & Broadway" are the same place.
     5. About a third of crashes have no borough. Where the crash has valid
        coordinates, the borough is filled in from the most common reported
        borough in the same ~0.1 km2 H3 cell. BOROUGH_SOURCE records whether
        each value was reported or imputed.
     6. "Unspecified" contributing factors and numeric junk values are NULL.
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.STAGING;

-- -----------------------------------------------------------------------------
-- Reusable cleaning rules as SQL UDFs (unit-testable, used by several models)
-- -----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION CLEAN_FACTOR(factor VARCHAR)
RETURNS VARCHAR
COMMENT = 'Normalizes a contributing factor. Unspecified, blank and numeric junk become NULL.'
AS
$$
    CASE
        WHEN factor IS NULL OR TRIM(factor) = ''         THEN NULL
        WHEN UPPER(TRIM(factor)) = 'UNSPECIFIED'          THEN NULL
        WHEN REGEXP_LIKE(TRIM(factor), '[0-9]+')          THEN NULL
        WHEN UPPER(TRIM(factor)) = 'ILLNES'               THEN 'Illness'
        ELSE INITCAP(LOWER(TRIM(factor)))
    END
$$;

CREATE OR REPLACE FUNCTION FACTOR_GROUP(factor VARCHAR)
RETURNS VARCHAR
COMMENT = 'Groups ~60 NYPD contributing factors into categories a safety team can act on.'
AS
$$
    CASE
        WHEN factor IS NULL THEN NULL
        WHEN UPPER(factor) LIKE ANY ('%INATTENTION%', '%DISTRACTION%', '%CELL PHONE%', '%TEXTING%',
                                     '%ELECTRONIC DEVICE%', '%NAVIGATION DEVICE%', '%HEADPHONES%',
                                     '%EATING OR DRINKING%')
            THEN 'Distraction'
        WHEN UPPER(factor) LIKE ANY ('%ALCOHOL%', '%DRUGS%', '%PRESCRIPTION%', '%FATIGUED%', '%DROWSY%',
                                     '%FELL ASLEEP%', '%LOST CONSCIOUSNESS%', '%ILLNES%', '%PHYSICAL DISABILITY%')
            THEN 'Impairment / fatigue / medical'
        WHEN UPPER(factor) LIKE ANY ('%UNSAFE SPEED%', '%AGGRESSIVE%', '%ROAD RAGE%')
            THEN 'Speeding / aggressive driving'
        WHEN UPPER(factor) LIKE '%FAILURE TO YIELD%'
            THEN 'Failure to yield'
        WHEN UPPER(factor) LIKE '%TRAFFIC CONTROL DISREGARDED%'
            THEN 'Disregarded traffic control'
        WHEN UPPER(factor) LIKE '%FOLLOWING TOO CLOSELY%'
            THEN 'Following too closely'
        WHEN UPPER(factor) LIKE ANY ('%LANE CHANGING%', '%PASSING%', '%TURNING IMPROPERLY%', '%BACKING UNSAFELY%',
                                     '%LANE USAGE%', '%FAILURE TO KEEP RIGHT%', '%DRIVER INEXPERIENCE%',
                                     '%OVERSIZED VEHICLE%')
            THEN 'Improper maneuver'
        WHEN UPPER(factor) LIKE ANY ('%PEDESTRIAN/BICYCLIST%', '%PEDESTRIAN%ERROR%')
            THEN 'Pedestrian / cyclist error'
        WHEN UPPER(factor) LIKE ANY ('%BRAKES%', '%STEERING%', '%TIRE%', '%ACCELERATOR%', '%HEADLIGHTS%',
                                     '%LIGHTING DEFECTS%', '%TOW HITCH%', '%WINDSHIELD%')
            THEN 'Vehicle defect'
        WHEN UPPER(factor) LIKE ANY ('%PAVEMENT%', '%GLARE%', '%VIEW OBSTRUCTED%', '%OBSTRUCTION%',
                                     '%LANE MARKING%', '%TRAFFIC CONTROL DEVICE%', '%SHOULDERS%', '%ANIMALS%')
            THEN 'Road / environment'
        ELSE 'Other'
    END
$$;

CREATE OR REPLACE FUNCTION VEHICLE_CATEGORY(vehicle_type VARCHAR)
RETURNS VARCHAR
COMMENT = 'Maps hundreds of free-text vehicle types to a small set of categories. Order of checks matters.'
AS
$$
    CASE
        WHEN vehicle_type IS NULL OR TRIM(vehicle_type) = '' THEN 'Unknown'
        -- e-micromobility first, so "E-BIKE" is not caught by the bicycle rule
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(E-BIKE|EBIKE|E BIKE|E-BIK|E-SCOOT|ESCOOTER|E SCOOTER|SCOOTER|MOPED|MINIBIKE|MINI BIKE).*')
            THEN 'E-bike / e-scooter / moped'
        -- motorcycles before bicycles, so "MOTORBIKE" / "DIRT BIKE" are not caught by "BIKE"
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(MOTORCYCLE|MOTORBIKE|DIRT BIKE|MOTOR CYCLE).*')
            THEN 'Motorcycle'
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(BIKE|BICYCLE|BICY|CITIBIKE).*')
            THEN 'Bicycle'
        -- emergency before trucks, so "FIRE TRUCK" is not a truck
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(AMBULANCE|AMBUL|FIRE|FDNY|POLICE|NYPD|EMS).*')
            THEN 'Emergency vehicle'
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(BUS).*')
            THEN 'Bus'
        -- trucks before taxis, so "CHASSIS CAB" is a truck
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(TRUCK|TRK|VAN|TRACTOR|TRAILER|BOX|DUMP|TANKER|FLAT|GARBAGE|REFUSE|PICK|CONCRETE|MIXER|BEVERAGE|TOW TR|CARRY ALL|ARMORED|DELIVERY|UTILITY TR|COMMERCIAL|CHASSIS).*')
            THEN 'Truck / van'
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(TAXI|LIVERY|CAB|LIMO|FOR HIRE).*')
            THEN 'Taxi / for-hire'
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(SPORT UTILITY|SUV|STATION WAGON|WAGON).*')
            THEN 'SUV'
        WHEN REGEXP_LIKE(UPPER(vehicle_type), '.*(SEDAN|PASSENGER|CONVERTIBLE|COUPE|2 DR|4 DR|HATCHBACK).*')
            THEN 'Car'
        ELSE 'Other / unknown'
    END
$$;

-- -----------------------------------------------------------------------------
-- STG_COLLISIONS
-- -----------------------------------------------------------------------------

CREATE OR REPLACE TABLE STG_COLLISIONS
COMMENT = 'One row per collision: typed, cleaned, de-duplicated. Source: RAW.COLLISIONS'
AS
WITH deduped AS (
    SELECT *
    FROM ROAD_SAFETY.RAW.COLLISIONS
    QUALIFY ROW_NUMBER() OVER (
        PARTITION BY LOWER(TRIM(collision_id))
        ORDER BY _loaded_at DESC, _source_file DESC, _source_row DESC
    ) = 1
),

typed AS (
    SELECT
        -- collision_id arrives as a 32-character hex string, so it stays text
        NULLIF(LOWER(TRIM(collision_id)), '')                         AS collision_id,
        TRY_TO_DATE(crash_date, 'YYYY-MM-DD')                          AS crash_date,
        TRY_TO_TIME(crash_time, 'HH24:MI')                             AS crash_time,
        NULLIF(UPPER(TRIM(borough)), '')                               AS borough_reported,
        IFF(REGEXP_LIKE(TRIM(zip_code), '[0-9]{5}'), TRIM(zip_code), NULL) AS zip_code,
        TRY_TO_DOUBLE(latitude)                                        AS latitude_raw,
        TRY_TO_DOUBLE(longitude)                                       AS longitude_raw,
        NULLIF(INITCAP(REGEXP_REPLACE(TRIM(on_street_name),    '\\s+', ' ')), '') AS on_street,
        NULLIF(INITCAP(REGEXP_REPLACE(TRIM(cross_street_name), '\\s+', ' ')), '') AS cross_street,
        NULLIF(INITCAP(REGEXP_REPLACE(TRIM(off_street_name),   '\\s+', ' ')), '') AS off_street,
        COALESCE(TRY_TO_NUMBER(number_of_persons_injured),     0)      AS persons_injured,
        COALESCE(TRY_TO_NUMBER(number_of_persons_killed),      0)      AS persons_killed,
        COALESCE(TRY_TO_NUMBER(number_of_pedestrians_injured), 0)      AS pedestrians_injured,
        COALESCE(TRY_TO_NUMBER(number_of_pedestrians_killed),  0)      AS pedestrians_killed,
        COALESCE(TRY_TO_NUMBER(number_of_cyclist_injured),     0)      AS cyclists_injured,
        COALESCE(TRY_TO_NUMBER(number_of_cyclist_killed),      0)      AS cyclists_killed,
        COALESCE(TRY_TO_NUMBER(number_of_motorist_injured),    0)      AS motorists_injured,
        COALESCE(TRY_TO_NUMBER(number_of_motorist_killed),     0)      AS motorists_killed,
        contributing_factor_vehicle_1, contributing_factor_vehicle_2, contributing_factor_vehicle_3,
        contributing_factor_vehicle_4, contributing_factor_vehicle_5,
        vehicle_type_code_1, vehicle_type_code_2, vehicle_type_code_3,
        vehicle_type_code_4, vehicle_type_code_5,
        _source_file,
        _loaded_at
    FROM deduped
),

located AS (
    SELECT
        t.*,
        COALESCE(latitude_raw  BETWEEN 40.49  AND 40.92
             AND longitude_raw BETWEEN -74.27 AND -73.68, FALSE)       AS has_valid_location,
        IFF(has_valid_location, latitude_raw,  NULL)                   AS latitude,
        IFF(has_valid_location, longitude_raw, NULL)                   AS longitude,
        IFF(has_valid_location,
            H3_LATLNG_TO_CELL_STRING(latitude_raw, longitude_raw, 9),
            NULL)                                                      AS h3_cell_r9
    FROM typed t
),

-- Most common reported borough in each H3 cell, used to fill missing boroughs.
cell_borough AS (
    SELECT
        h3_cell_r9,
        borough_reported AS cell_borough
    FROM located
    WHERE borough_reported IS NOT NULL
      AND h3_cell_r9 IS NOT NULL
    GROUP BY h3_cell_r9, borough_reported
    QUALIFY ROW_NUMBER() OVER (PARTITION BY h3_cell_r9 ORDER BY COUNT(*) DESC, borough_reported) = 1
)

SELECT
    l.collision_id,
    l.crash_date,
    l.crash_time,
    YEAR(l.crash_date)                                     AS crash_year,
    DATE_TRUNC('month', l.crash_date)                      AS crash_month,
    DAYOFWEEKISO(l.crash_date)                             AS day_of_week,     -- 1 = Monday
    DAYNAME(l.crash_date)                                  AS day_name,
    HOUR(l.crash_time)                                     AS crash_hour,

    COALESCE(l.borough_reported, cb.cell_borough)          AS borough,
    CASE
        WHEN l.borough_reported IS NOT NULL THEN 'reported'
        WHEN cb.cell_borough    IS NOT NULL THEN 'imputed_h3'
    END                                                    AS borough_source,
    l.zip_code,
    l.has_valid_location,
    l.latitude,
    l.longitude,
    l.h3_cell_r9,

    l.on_street,
    l.cross_street,
    l.off_street,
    (l.on_street IS NOT NULL AND l.cross_street IS NOT NULL) AS is_intersection,
    CASE
        WHEN l.on_street IS NOT NULL AND l.cross_street IS NOT NULL
            THEN LEAST(l.on_street, l.cross_street) || ' & ' || GREATEST(l.on_street, l.cross_street)
        ELSE COALESCE(l.on_street, l.off_street)
    END                                                    AS location_name,

    l.persons_injured,
    l.persons_killed,
    l.pedestrians_injured,
    l.pedestrians_killed,
    l.cyclists_injured,
    l.cyclists_killed,
    l.motorists_injured,
    l.motorists_killed,
    l.pedestrians_injured + l.cyclists_injured             AS vulnerable_injured,  -- pedestrians + cyclists
    l.pedestrians_killed  + l.cyclists_killed              AS vulnerable_killed,
    (l.persons_injured > 0 OR l.persons_killed > 0)        AS is_injury_crash,
    (l.persons_killed > 0)                                 AS is_fatal_crash,

      IFF(l.vehicle_type_code_1 IS NOT NULL OR l.contributing_factor_vehicle_1 IS NOT NULL, 1, 0)
    + IFF(l.vehicle_type_code_2 IS NOT NULL OR l.contributing_factor_vehicle_2 IS NOT NULL, 1, 0)
    + IFF(l.vehicle_type_code_3 IS NOT NULL OR l.contributing_factor_vehicle_3 IS NOT NULL, 1, 0)
    + IFF(l.vehicle_type_code_4 IS NOT NULL OR l.contributing_factor_vehicle_4 IS NOT NULL, 1, 0)
    + IFF(l.vehicle_type_code_5 IS NOT NULL OR l.contributing_factor_vehicle_5 IS NOT NULL, 1, 0)
                                                           AS vehicle_count,

    l.contributing_factor_vehicle_1, l.contributing_factor_vehicle_2, l.contributing_factor_vehicle_3,
    l.contributing_factor_vehicle_4, l.contributing_factor_vehicle_5,
    l.vehicle_type_code_1, l.vehicle_type_code_2, l.vehicle_type_code_3,
    l.vehicle_type_code_4, l.vehicle_type_code_5,
    l._source_file,
    l._loaded_at
FROM located l
LEFT JOIN cell_borough cb
    ON l.h3_cell_r9 = cb.h3_cell_r9;

-- How much did each cleaning step matter?
SELECT
    COUNT(*)                                           AS collisions,
    COUNT_IF(crash_date IS NULL)                       AS unparseable_dates,
    ROUND(100 * AVG(IFF(has_valid_location, 1, 0)), 1) AS pct_valid_location,
    COUNT_IF(borough_source = 'reported')              AS borough_reported,
    COUNT_IF(borough_source = 'imputed_h3')            AS borough_imputed,
    COUNT_IF(borough IS NULL)                          AS borough_still_missing
FROM STG_COLLISIONS;
