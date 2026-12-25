/* =============================================================================
   01_load_raw.sql
   Lands the collisions CSV in RAW.COLLISIONS, every column as text.

   Before running the COPY at the bottom, upload data/collisions.csv.gz
   (made by scripts/download_collisions.py) to the stage created below.
   Two ways:

   A) Snowsight (no install):
      Data > Databases > ROAD_SAFETY > RAW > Stages > COLLISIONS_STAGE
      > "+ Files" > choose data/collisions.csv.gz > Upload

   B) Snowflake CLI (https://docs.snowflake.com/developer-guide/snowflake-cli):
      snow stage copy data/collisions.csv.gz @ROAD_SAFETY.RAW.COLLISIONS_STAGE

   Why land everything as text? A load should never fail or silently drop
   rows because one value is malformed. Typing and cleaning happen in
   02_staging.sql, where bad values are counted by the data quality tests.
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.RAW;

CREATE FILE FORMAT IF NOT EXISTS CSV_COLLISIONS
  TYPE                           = CSV
  FIELD_DELIMITER                = ','
  SKIP_HEADER                    = 1
  FIELD_OPTIONALLY_ENCLOSED_BY   = '"'
  EMPTY_FIELD_AS_NULL            = TRUE
  NULL_IF                        = ('')
  TRIM_SPACE                     = TRUE
  ERROR_ON_COLUMN_COUNT_MISMATCH = TRUE
  COMPRESSION                    = AUTO;

CREATE STAGE IF NOT EXISTS COLLISIONS_STAGE
  FILE_FORMAT = CSV_COLLISIONS
  DIRECTORY   = (ENABLE = TRUE)
  COMMENT     = 'Upload data/collisions.csv.gz here';

-- >>> Upload the file now (see the header), then continue. <<<
LIST @COLLISIONS_STAGE;

-- Column order matches OUTPUT_COLUMNS in scripts/download_collisions.py.
CREATE OR REPLACE TABLE COLLISIONS (
    collision_id                     VARCHAR,
    crash_date                       VARCHAR,
    crash_time                       VARCHAR,
    borough                          VARCHAR,
    zip_code                         VARCHAR,
    latitude                         VARCHAR,
    longitude                        VARCHAR,
    on_street_name                   VARCHAR,
    cross_street_name                VARCHAR,
    off_street_name                  VARCHAR,
    number_of_persons_injured        VARCHAR,
    number_of_persons_killed         VARCHAR,
    number_of_pedestrians_injured    VARCHAR,
    number_of_pedestrians_killed     VARCHAR,
    number_of_cyclist_injured        VARCHAR,
    number_of_cyclist_killed         VARCHAR,
    number_of_motorist_injured       VARCHAR,
    number_of_motorist_killed        VARCHAR,
    contributing_factor_vehicle_1    VARCHAR,
    contributing_factor_vehicle_2    VARCHAR,
    contributing_factor_vehicle_3    VARCHAR,
    contributing_factor_vehicle_4    VARCHAR,
    contributing_factor_vehicle_5    VARCHAR,
    vehicle_type_code_1              VARCHAR,
    vehicle_type_code_2              VARCHAR,
    vehicle_type_code_3              VARCHAR,
    vehicle_type_code_4              VARCHAR,
    vehicle_type_code_5              VARCHAR,
    -- lineage columns
    _source_file                     VARCHAR,
    _source_row                      NUMBER,
    _loaded_at                       TIMESTAMP_LTZ
)
COMMENT = 'NYC Motor Vehicle Collisions - Crashes (NYC Open Data h9gi-nx95), as delivered';

COPY INTO COLLISIONS
FROM (
    SELECT
        $1,  $2,  $3,  $4,  $5,  $6,  $7,  $8,  $9,  $10,
        $11, $12, $13, $14, $15, $16, $17, $18, $19, $20,
        $21, $22, $23, $24, $25, $26, $27, $28,
        METADATA$FILENAME,
        METADATA$FILE_ROW_NUMBER,
        CURRENT_TIMESTAMP()
    FROM @COLLISIONS_STAGE
)
PATTERN  = '.*collisions.*[.]csv([.]gz)?'
ON_ERROR = ABORT_STATEMENT;

-- Sanity check: row count and date range as text.
SELECT
    COUNT(*)                  AS rows_loaded,
    COUNT(DISTINCT collision_id) AS distinct_collisions,
    MIN(crash_date)           AS first_date,
    MAX(crash_date)           AS last_date
FROM COLLISIONS;
