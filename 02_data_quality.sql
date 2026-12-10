/*
=====================================================================
 TfL Transport Analysis | 02_data_quality.sql
---------------------------------------------------------------------
 Purpose : Measure data quality in the raw TfL tables before any
           cleaning, and store every result in audit.dq_report.
 Tables  : raw.journeys, raw.taps, raw.stations
 Output  : audit.dq_report (one row per check per run)
 Run     : top to bottom; safe to re-run (each run adds new rows
           with a timestamp, so results can be compared over time)
=====================================================================
*/


/* ------------------------------------------------------------------
   0. SETUP
   Requires 01_load_raw.sql to have been run first (it creates the
   schemas and loads the raw tables).
------------------------------------------------------------------- */
USE tfl_practice;
GO

IF OBJECT_ID('dbo.dq_report') IS NOT NULL DROP TABLE dbo.dq_report;   -- old version, replaced below
GO


/* ------------------------------------------------------------------
   1. RESULTS TABLE
   Created once; every run adds rows, so before/after cleaning
   results can be compared using run_at.
------------------------------------------------------------------- */
IF OBJECT_ID('audit.dq_report') IS NULL
CREATE TABLE audit.dq_report (
    run_at        DATETIME2     NOT NULL DEFAULT SYSDATETIME(),
    check_id      VARCHAR(5)    NOT NULL,
    dimension     VARCHAR(20)   NOT NULL,   -- Completeness, Uniqueness, Validity, Integrity
    issue         VARCHAR(100)  NOT NULL,
    table_name    VARCHAR(30)   NOT NULL,
    rows_affected INT,
    total_rows    INT,
    pct_of_table  DECIMAL(5,2)
);
GO


/* ------------------------------------------------------------------
   DQ1  Completeness: incomplete journeys (no tap OUT)
------------------------------------------------------------------- */

-- Detail: how many, what share of all journeys, and the fare charged on them
SELECT COUNT(*)                                        AS total_journeys,
       COUNT(*) - COUNT(exit_station_id)                AS incomplete_journeys,
       CAST((COUNT(*) - COUNT(exit_station_id)) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))     AS incomplete_pct,
       SUM(CASE WHEN exit_station_id IS NULL THEN fare ELSE 0 END) AS fare_on_incomplete
FROM raw.journeys;

-- Detail: what fare incomplete journeys were charged, by card type
SELECT c.card_type, j.fare, COUNT(*) AS journeys
FROM raw.journeys j
JOIN raw.cards c ON j.card_id = c.card_id
WHERE j.exit_station_id IS NULL
GROUP BY c.card_type, j.fare
ORDER BY journeys DESC;

-- Summary row for the report
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ1', 'Completeness', 'Incomplete journeys (no tap OUT)', 'journeys',
       SUM(CASE WHEN exit_station_id IS NULL THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN exit_station_id IS NULL THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM raw.journeys;

/* Finding (expected; confirm with your run): 634 incomplete journeys
   (2.95% of 21,496), charged £5,880.60 in total. 594 were charged the
   maximum fare of £9.90; the other 40 were charged £0.00 because they
   were made on Freedom Pass (29) and Child (11) cards, which travel free.
   Decision: keep these journeys and flag them (is_incomplete = 1) in
   staging; they are real trips, and the max-fare revenue matters. */


/* ------------------------------------------------------------------
   DQ2  Uniqueness: duplicate taps
   Same card, same station, same tap type, within 10 seconds of the
   previous tap.
------------------------------------------------------------------- */

-- Detail: every duplicate tap with the gap to the previous one
WITH taps_with_prev AS (
    SELECT tap_id, card_id, station_id, tap_type, tap_time,
           LAG(tap_time) OVER (PARTITION BY card_id, station_id, tap_type
                               ORDER BY tap_time) AS prev_tap_time
    FROM raw.taps
)
SELECT tap_id, card_id, station_id, tap_type, tap_time, prev_tap_time,
       DATEDIFF(SECOND, prev_tap_time, tap_time) AS gap_sec
FROM taps_with_prev
WHERE DATEDIFF(SECOND, prev_tap_time, tap_time) < 10
ORDER BY gap_sec;

-- Summary row for the report
WITH taps_with_prev AS (
    SELECT tap_time,
           LAG(tap_time) OVER (PARTITION BY card_id, station_id, tap_type
                               ORDER BY tap_time) AS prev_tap_time
    FROM raw.taps
)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ2', 'Uniqueness', 'Duplicate taps (within 10 seconds)', 'taps',
       SUM(CASE WHEN DATEDIFF(SECOND, prev_tap_time, tap_time) < 10 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN DATEDIFF(SECOND, prev_tap_time, tap_time) < 10 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM taps_with_prev;

/* Finding: 25 duplicate taps (0.06% of taps), recorded 1–4 seconds after
   the original tap.
   Decision: remove the repeat taps in staging, keeping the first tap. */


/* ------------------------------------------------------------------
   DQ3  Validity: impossible journey times
   DQ3a  exit recorded before entry (negative duration)
   DQ3b  journeys of 0–59 seconds between stations
   Only completed journeys can be checked, so the % uses completed
   journeys (exit_time not NULL) as the denominator.
------------------------------------------------------------------- */

-- Detail: station names, times and duration so a reviewer can see why
-- each one is impossible (LEFT JOIN so journeys with an unknown station
-- still appear)
WITH journey_times AS (
    SELECT journey_id, entry_station_id, exit_station_id, entry_time, exit_time,
           DATEDIFF(SECOND, entry_time, exit_time) AS duration_sec
    FROM raw.journeys
    WHERE exit_time IS NOT NULL
)
SELECT jt.journey_id,
       s_in.station_name  AS entry_station,
       s_out.station_name AS exit_station,
       jt.entry_time,
       jt.exit_time,
       jt.duration_sec
FROM journey_times jt
LEFT JOIN raw.stations s_in  ON jt.entry_station_id = s_in.station_id
LEFT JOIN raw.stations s_out ON jt.exit_station_id  = s_out.station_id
WHERE jt.duration_sec < 60
ORDER BY jt.duration_sec;

-- Summary rows for the report
WITH journey_times AS (
    SELECT DATEDIFF(SECOND, entry_time, exit_time) AS duration_sec
    FROM raw.journeys
    WHERE exit_time IS NOT NULL
)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ3a', 'Validity', 'Exit time before entry time', 'journeys',
       SUM(CASE WHEN duration_sec < 0 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN duration_sec < 0 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM journey_times
UNION ALL
SELECT 'DQ3b', 'Validity', 'Impossible journeys (0-59 seconds)', 'journeys',
       SUM(CASE WHEN duration_sec BETWEEN 0 AND 59 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN duration_sec BETWEEN 0 AND 59 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM journey_times;

/* Finding: 0 journeys with exit before entry. 12 journeys (0.06% of
   20,862 completed journeys) recorded durations under 60 seconds between
   distant stations (e.g. Morden -> Camden Town in 35 seconds), which
   points to timestamp errors.
   Decision: exclude them from journey-time analysis; keep them in a
   rejected table with the reason. */


/* ------------------------------------------------------------------
   DQ4  Integrity: orphan station IDs
   Entry or exit station not found in raw.stations.
   Incomplete journeys (no exit) are not counted as orphan exits.
------------------------------------------------------------------- */

-- Detail: entry and exit orphans counted separately
SELECT SUM(CASE WHEN s_in.station_id IS NULL THEN 1 ELSE 0 END) AS orphan_entry_stations,
       SUM(CASE WHEN j.exit_station_id IS NOT NULL
                 AND s_out.station_id IS NULL THEN 1 ELSE 0 END) AS orphan_exit_stations
FROM raw.journeys j
LEFT JOIN raw.stations s_in  ON j.entry_station_id = s_in.station_id
LEFT JOIN raw.stations s_out ON j.exit_station_id  = s_out.station_id;

-- Summary row for the report
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ4', 'Integrity', 'Orphan station IDs (entry or exit)', 'journeys',
       SUM(CASE WHEN s_in.station_id IS NULL
                  OR (j.exit_station_id IS NOT NULL AND s_out.station_id IS NULL)
                THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN s_in.station_id IS NULL
                       OR (j.exit_station_id IS NOT NULL AND s_out.station_id IS NULL)
                     THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM raw.journeys j
LEFT JOIN raw.stations s_in  ON j.entry_station_id = s_in.station_id
LEFT JOIN raw.stations s_out ON j.exit_station_id  = s_out.station_id;

/* Finding (expected; confirm with your run): 0 orphan entry stations and
   0 orphan exit stations. Every station ID in journeys exists in stations.
   Decision: no action needed. Keep the check, because it protects the
   star schema's foreign keys if new data is loaded later. */


/* ------------------------------------------------------------------
   REPORT: results of the latest run
------------------------------------------------------------------- */
SELECT check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table, run_at
FROM audit.dq_report
WHERE run_at >= (SELECT DATEADD(MINUTE, -5, MAX(run_at)) FROM audit.dq_report)
ORDER BY check_id;
