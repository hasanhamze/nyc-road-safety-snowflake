/* =============================================================================
   05_analysis.sql
   The analysis. Each query answers one question a city road safety team
   would ask. Run them one at a time and copy the headline numbers into the
   "Key findings" section of the README.

   Most queries use the last three complete calendar years, so a partial
   current year never distorts the comparison.
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.ANALYTICS;

-- Last complete calendar year in the data (the current year is usually partial).
SET last_full_year = (
    SELECT YEAR(MAX(crash_date)) - IFF(MAX(crash_date) < DATE_FROM_PARTS(YEAR(MAX(crash_date)), 12, 31), 1, 0)
    FROM FCT_CRASHES
);
SET first_window_year = $last_full_year - 2;
SELECT $first_window_year AS window_start_year, $last_full_year AS window_end_year;


/* -----------------------------------------------------------------------------
   Q1. Is the problem getting better or worse?
   Yearly crashes, injuries and deaths, split by road user, with year-over-year change.
----------------------------------------------------------------------------- */
WITH yearly AS (
    SELECT
        crash_year,
        COUNT(*)                     AS crashes,
        COUNT_IF(is_injury_crash)    AS injury_crashes,
        SUM(persons_injured)         AS injured,
        SUM(persons_killed)          AS killed,
        SUM(pedestrians_killed)      AS pedestrians_killed,
        SUM(cyclists_killed)         AS cyclists_killed,
        SUM(motorists_killed)        AS motorists_killed
    FROM FCT_CRASHES
    WHERE crash_year <= $last_full_year
    GROUP BY crash_year
)
SELECT
    *,
    ROUND(100 * (injured / NULLIF(LAG(injured) OVER (ORDER BY crash_year), 0) - 1), 1) AS injured_yoy_pct,
    ROUND(100 * (killed  / NULLIF(LAG(killed)  OVER (ORDER BY crash_year), 0) - 1), 1) AS killed_yoy_pct
FROM yearly
ORDER BY crash_year;


/* -----------------------------------------------------------------------------
   Q2. Who gets hurt?
   Pedestrians and cyclists are a minority of people injured. Are they a
   larger share of the people killed? (Lethality = deaths per 1,000 injuries.)
----------------------------------------------------------------------------- */
WITH totals AS (
    SELECT
        SUM(pedestrians_injured) AS ped_inj, SUM(pedestrians_killed) AS ped_k,
        SUM(cyclists_injured)    AS cyc_inj, SUM(cyclists_killed)    AS cyc_k,
        SUM(motorists_injured)   AS mot_inj, SUM(motorists_killed)   AS mot_k
    FROM FCT_CRASHES
    WHERE crash_year BETWEEN $first_window_year AND $last_full_year
),
by_user AS (
    SELECT 'Pedestrians' AS road_user, ped_inj AS injured, ped_k AS killed FROM totals
    UNION ALL SELECT 'Cyclists',  cyc_inj, cyc_k FROM totals
    UNION ALL SELECT 'Motorists', mot_inj, mot_k FROM totals
)
SELECT
    road_user,
    injured,
    killed,
    ROUND(100 * RATIO_TO_REPORT(injured) OVER (), 1) AS pct_of_injured,
    ROUND(100 * RATIO_TO_REPORT(killed)  OVER (), 1) AS pct_of_killed,
    ROUND(1000 * DIV0(killed, injured), 1)           AS deaths_per_1000_injuries
FROM by_user
ORDER BY killed DESC;


/* -----------------------------------------------------------------------------
   Q3. When are crashes most dangerous?
   Crash volume peaks at rush hour, but are late-night crashes more severe?
   Note: 00:00 can be over-represented because some reports default to midnight.
----------------------------------------------------------------------------- */
SELECT
    crash_hour,
    COUNT(*)                                                   AS crashes,
    COUNT_IF(is_injury_crash)                                  AS injury_crashes,
    COUNT_IF(is_fatal_crash)                                   AS fatal_crashes,
    ROUND(100  * DIV0(COUNT_IF(is_injury_crash), COUNT(*)), 1) AS injury_crash_pct,
    ROUND(1000 * DIV0(COUNT_IF(is_fatal_crash),  COUNT(*)), 2) AS fatal_per_1000_crashes
FROM FCT_CRASHES
WHERE crash_year BETWEEN $first_window_year AND $last_full_year
  AND crash_hour IS NOT NULL
GROUP BY crash_hour
ORDER BY crash_hour;


/* -----------------------------------------------------------------------------
   Q4. Hour x day-of-week pattern of injury crashes (heatmap data).
   Average injury crashes per hour slot per week.
----------------------------------------------------------------------------- */
WITH weeks AS (
    SELECT COUNT(*) / 7.0 AS n_weeks
    FROM DIM_DATE
    WHERE year BETWEEN $first_window_year AND $last_full_year
)
SELECT
    c.day_of_week,
    c.day_name,
    c.crash_hour,
    ROUND(COUNT_IF(c.is_injury_crash) / MAX(w.n_weeks), 2) AS avg_injury_crashes_per_week
FROM FCT_CRASHES c, weeks w
WHERE c.crash_year BETWEEN $first_window_year AND $last_full_year
  AND c.crash_hour IS NOT NULL
GROUP BY c.day_of_week, c.day_name, c.crash_hour
ORDER BY c.day_of_week, c.crash_hour;


/* -----------------------------------------------------------------------------
   Q5. Which boroughs carry the highest burden per resident?
   Annual average injuries and deaths per 100,000 residents (2020 Census).
----------------------------------------------------------------------------- */
SELECT
    c.borough,
    p.population,
    ROUND(SUM(c.persons_injured)    / 3, 0)                                   AS avg_injured_per_year,
    ROUND(SUM(c.persons_killed)     / 3, 1)                                   AS avg_killed_per_year,
    ROUND(100000 * SUM(c.persons_injured)    / 3 / p.population, 1)           AS injured_per_100k,
    ROUND(100000 * SUM(c.persons_killed)     / 3 / p.population, 2)           AS killed_per_100k,
    ROUND(100000 * SUM(c.vulnerable_killed)  / 3 / p.population, 2)           AS ped_cyclist_killed_per_100k,
    ROUND(100 * AVG(IFF(c.borough_source = 'imputed_h3', 1, 0)), 1)           AS pct_borough_imputed
FROM FCT_CRASHES c
JOIN REF_BOROUGH_POPULATION p ON p.borough = c.borough
WHERE c.crash_year BETWEEN $first_window_year AND $last_full_year
GROUP BY c.borough, p.population
ORDER BY killed_per_100k DESC;


/* -----------------------------------------------------------------------------
   Q6. Why do crashes happen?
   Factor groups cited by police, ranked by fatal crashes. A crash can cite
   several groups, so shares can sum to more than 100%.
----------------------------------------------------------------------------- */
WITH window_crashes AS (
    SELECT * FROM FCT_CRASHES
    WHERE crash_year BETWEEN $first_window_year AND $last_full_year
)
SELECT
    b.factor_group,
    b.is_driver_behavior,
    COUNT(*)                                                      AS crashes,
    COUNT_IF(c.is_injury_crash)                                   AS injury_crashes,
    COUNT_IF(c.is_fatal_crash)                                    AS fatal_crashes,
    ROUND(100 * COUNT_IF(c.is_fatal_crash)
              / NULLIF((SELECT COUNT_IF(is_fatal_crash) FROM window_crashes), 0), 1) AS pct_of_all_fatal_crashes,
    ROUND(1000 * DIV0(COUNT_IF(c.is_fatal_crash), COUNT(*)), 2)   AS fatal_per_1000_crashes
FROM BRIDGE_CRASH_FACTOR_GROUP b
JOIN window_crashes c ON c.collision_id = b.collision_id
GROUP BY b.factor_group, b.is_driver_behavior
ORDER BY fatal_crashes DESC;

-- Headline: share of injury crashes where at least one driver-behavior factor was cited
SELECT
    ROUND(100 * DIV0(
        COUNT_IF(c.is_injury_crash AND d.collision_id IS NOT NULL),
        COUNT_IF(c.is_injury_crash AND f.collision_id IS NOT NULL)
    ), 1) AS pct_injury_crashes_with_driver_behavior_factor
FROM FCT_CRASHES c
LEFT JOIN (SELECT DISTINCT collision_id FROM BRIDGE_CRASH_FACTOR_GROUP WHERE is_driver_behavior) d
       ON d.collision_id = c.collision_id
LEFT JOIN (SELECT DISTINCT collision_id FROM BRIDGE_CRASH_FACTOR_GROUP) f   -- crashes with any specified factor
       ON f.collision_id = c.collision_id
WHERE c.crash_year BETWEEN $first_window_year AND $last_full_year;


/* -----------------------------------------------------------------------------
   Q7. Which vehicles are most deadly to pedestrians?
   Single-vehicle crashes that injured or killed a pedestrian, so the vehicle
   listed is the one that struck them.
----------------------------------------------------------------------------- */
SELECT
    v.vehicle_category,
    COUNT(*)                                                         AS pedestrian_crashes,
    SUM(c.pedestrians_injured)                                       AS pedestrians_injured,
    SUM(c.pedestrians_killed)                                        AS pedestrians_killed,
    ROUND(1000 * DIV0(SUM(c.pedestrians_killed), COUNT(*)), 1)       AS ped_deaths_per_1000_crashes
FROM FCT_CRASHES c
JOIN FCT_CRASH_VEHICLES v ON v.collision_id = c.collision_id AND v.vehicle_seq = 1
WHERE c.crash_year BETWEEN $first_window_year AND $last_full_year
  AND c.vehicle_count = 1
  AND (c.pedestrians_injured > 0 OR c.pedestrians_killed > 0)
GROUP BY v.vehicle_category
HAVING COUNT(*) >= 50                                                -- avoid tiny-sample rates
ORDER BY ped_deaths_per_1000_crashes DESC;


/* -----------------------------------------------------------------------------
   Q8. Is e-micromobility an emerging risk?
   Crashes involving an e-bike, e-scooter or moped, by year.
----------------------------------------------------------------------------- */
SELECT
    c.crash_year,
    COUNT(DISTINCT c.collision_id)                              AS crashes_involving_e_micromobility,
    SUM(c.persons_injured)                                      AS injured,
    SUM(c.persons_killed)                                       AS killed
FROM FCT_CRASHES c
WHERE c.crash_year <= $last_full_year
  AND EXISTS (
      SELECT 1 FROM FCT_CRASH_VEHICLES v
      WHERE v.collision_id = c.collision_id
        AND v.vehicle_category = 'E-bike / e-scooter / moped'
  )
GROUP BY c.crash_year
ORDER BY c.crash_year;


/* -----------------------------------------------------------------------------
   Q9. Where? The 25 intersections where the most pedestrians and cyclists
   were injured. (Raw counts favor busy places; see the Snowpark risk score
   in python/risk_score.py for a statistically adjusted ranking.)
----------------------------------------------------------------------------- */
SELECT
    location_name,
    borough,
    COUNT(*)                     AS crashes,
    SUM(vulnerable_injured)      AS ped_cyclist_injured,
    SUM(vulnerable_killed)       AS ped_cyclist_killed,
    SUM(persons_injured)         AS all_injured,
    ROUND(AVG(latitude), 5)      AS latitude,
    ROUND(AVG(longitude), 5)     AS longitude
FROM FCT_CRASHES
WHERE crash_year BETWEEN $first_window_year AND $last_full_year
  AND is_intersection
GROUP BY location_name, borough
ORDER BY ped_cyclist_injured DESC
LIMIT 25;


/* -----------------------------------------------------------------------------
   Q10. Weekday vs weekend: crashes and deaths per day.
----------------------------------------------------------------------------- */
WITH per_day AS (
    SELECT
        d.date_day,
        d.is_weekend,
        COUNT(c.collision_id)                AS crashes,
        COALESCE(SUM(c.persons_killed), 0)   AS killed
    FROM DIM_DATE d
    LEFT JOIN FCT_CRASHES c ON c.crash_date = d.date_day
    WHERE d.year BETWEEN $first_window_year AND $last_full_year
    GROUP BY d.date_day, d.is_weekend
)
SELECT
    IFF(is_weekend, 'Weekend', 'Weekday')   AS day_type,
    COUNT(*)                                AS days,
    ROUND(AVG(crashes), 1)                  AS avg_crashes_per_day,
    ROUND(AVG(killed), 3)                   AS avg_deaths_per_day,
    ROUND(1000 * DIV0(SUM(killed), SUM(crashes)), 2) AS deaths_per_1000_crashes
FROM per_day
GROUP BY is_weekend
ORDER BY day_type;


/* -----------------------------------------------------------------------------
   Q11. Priority locations (run python/risk_score.py first).
----------------------------------------------------------------------------- */
SELECT priority_rank, priority_tier, top_location, borough,
       injury_crashes, vru_injured, killed,
       eb_vru_injured, trend_ratio, priority_score
FROM HOTSPOT_PRIORITY
ORDER BY priority_rank
LIMIT 25;
