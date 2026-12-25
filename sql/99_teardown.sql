/* =============================================================================
   99_teardown.sql
   Removes everything this project created. Run it when you're done
   (after taking screenshots for the README) to stop storage costs.
============================================================================= */

USE ROLE SYSADMIN;
DROP STREAMLIT  IF EXISTS ROAD_SAFETY.ANALYTICS.ROAD_SAFETY_DASHBOARD;
DROP DATABASE   IF EXISTS ROAD_SAFETY;
DROP WAREHOUSE  IF EXISTS ROAD_SAFETY_WH;

USE ROLE ACCOUNTADMIN;
DROP RESOURCE MONITOR IF EXISTS ROAD_SAFETY_RM;
