/* =============================================================================
   00_setup.sql
   Creates the warehouse, database and schemas for the project, plus a
   resource monitor that suspends the warehouse before it can burn through
   your trial credits.

   Run in a Snowsight SQL worksheet. Trial users have ACCOUNTADMIN and SYSADMIN.
   Objects are created with SYSADMIN (best practice); only the resource monitor
   needs ACCOUNTADMIN.
============================================================================= */

-- 1. Compute: the smallest warehouse, suspended after 60 seconds idle.
USE ROLE SYSADMIN;

CREATE WAREHOUSE IF NOT EXISTS ROAD_SAFETY_WH
  WAREHOUSE_SIZE      = 'XSMALL'
  AUTO_SUSPEND        = 60
  AUTO_RESUME         = TRUE
  INITIALLY_SUSPENDED = TRUE
  COMMENT             = 'NYC road safety portfolio project';

-- 2. Cost guardrail: suspend the warehouse after 10 credits in a month.
--    The whole project normally uses well under 3 credits.
USE ROLE ACCOUNTADMIN;

CREATE RESOURCE MONITOR IF NOT EXISTS ROAD_SAFETY_RM
  WITH CREDIT_QUOTA    = 10
       FREQUENCY       = MONTHLY
       START_TIMESTAMP = IMMEDIATELY
  TRIGGERS ON 75 PERCENT DO NOTIFY
           ON 100 PERCENT DO SUSPEND;

ALTER WAREHOUSE ROAD_SAFETY_WH SET RESOURCE_MONITOR = ROAD_SAFETY_RM;

-- 3. Storage: one database, three layers.
--    RAW       data exactly as it arrived (all text)
--    STAGING   typed, cleaned, de-duplicated
--    ANALYTICS modeled tables the analysis and dashboard read from
USE ROLE SYSADMIN;

CREATE DATABASE IF NOT EXISTS ROAD_SAFETY COMMENT = 'NYC motor vehicle collisions analysis';
CREATE SCHEMA IF NOT EXISTS ROAD_SAFETY.RAW;
CREATE SCHEMA IF NOT EXISTS ROAD_SAFETY.STAGING;
CREATE SCHEMA IF NOT EXISTS ROAD_SAFETY.ANALYTICS;

USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.RAW;

SHOW SCHEMAS IN DATABASE ROAD_SAFETY;
