/*
=====================================================================
 TfL Transport Analysis | 03_staging.sql                  (Phase 3)
---------------------------------------------------------------------
 Purpose : Fix the problems found in Phase 2 and build clean copies of
           every table in the stg schema. The raw tables are never
           changed, so every number can be traced back to its source.
 Input   : raw.* tables (01_load_raw.sql), findings in audit.dq_report
 Output  : stg.stations, stg.lines, stg.cards, stg.taps,
           stg.journeys, stg.rejected_journeys, stg.service,
           stg.disruptions
 Run     : after 02_data_quality.sql; safe to re-run (stg tables are
           dropped and rebuilt each time)

 Decisions taken from the Phase 2 audit
   DQ1  634 incomplete journeys    -> KEEP, flag is_incomplete = 1
   DQ2  25 duplicate taps          -> REMOVE the repeat, keep the first
   DQ3b 12 journeys under 60 sec   -> REJECT into stg.rejected_journeys
   DQ4  0 orphan stations          -> no action

 Assumption
   Peak = weekdays 06:30-09:30 and 16:00-19:00 (entry time).
=====================================================================
*/

USE tfl_practice;
GO

DROP TABLE IF EXISTS stg.taps, stg.journeys, stg.rejected_journeys,
                     stg.service, stg.disruptions,
                     stg.stations, stg.lines, stg.cards;
GO


/* ------------------------------------------------------------------
   1. REFERENCE TABLES: stations, lines, cards
   Clean copies with trimmed text.
------------------------------------------------------------------- */
CREATE TABLE stg.stations (
    station_id    INT          PRIMARY KEY,
    station_name  VARCHAR(60)  NOT NULL,
    zone          INT,
    borough       VARCHAR(40)
);

INSERT INTO stg.stations (station_id, station_name, zone, borough)
SELECT station_id, TRIM(station_name), zone, TRIM(borough)
FROM raw.stations;


CREATE TABLE stg.lines (
    line_id    INT          PRIMARY KEY,
    line_name  VARCHAR(30)  NOT NULL,
    mode       VARCHAR(20)
);

INSERT INTO stg.lines (line_id, line_name, mode)
SELECT line_id, TRIM(line_name), TRIM(mode)
FROM raw.lines;


CREATE TABLE stg.cards (
    card_id          INT          PRIMARY KEY,
    card_type        VARCHAR(20)  NOT NULL,
    registered_date  DATE
);

INSERT INTO stg.cards (card_id, card_type, registered_date)
SELECT card_id, TRIM(card_type), registered_date
FROM raw.cards;
GO


/* ------------------------------------------------------------------
   2. TAPS: remove duplicate taps (DQ2)
   A tap is a duplicate when the same card tapped the same type at the
   same station less than 10 seconds after its previous tap. The first
   tap is kept; the repeat is dropped.
   Expected: 42,383 - 25 = 42,358 rows
------------------------------------------------------------------- */
CREATE TABLE stg.taps (
    tap_id        INT          PRIMARY KEY,
    card_id       INT          NOT NULL,
    station_id    INT          NOT NULL,
    tap_time      DATETIME2(0) NOT NULL,
    tap_type      VARCHAR(3)   NOT NULL,
    payment_type  VARCHAR(15)
);

WITH taps_with_prev AS (
    SELECT tap_id, card_id, station_id, tap_time, tap_type, payment_type,
           LAG(tap_time) OVER (PARTITION BY card_id, station_id, tap_type
                               ORDER BY tap_time) AS prev_tap_time
    FROM raw.taps
)
INSERT INTO stg.taps (tap_id, card_id, station_id, tap_time, tap_type, payment_type)
SELECT tap_id, card_id, station_id, tap_time, tap_type, payment_type
FROM taps_with_prev
WHERE prev_tap_time IS NULL
   OR DATEDIFF(SECOND, prev_tap_time, tap_time) >= 10;
GO


/* ------------------------------------------------------------------
   3. REJECTED JOURNEYS: impossible journey times (DQ3)
   Kept with a reason instead of being deleted, so they can be
   reviewed or restored later.
   Expected: 12 rows (all under 60 seconds; none with exit before entry)
------------------------------------------------------------------- */
CREATE TABLE stg.rejected_journeys (
    journey_id        INT           PRIMARY KEY,
    card_id           INT,
    entry_station_id  INT,
    exit_station_id   INT,
    entry_time        DATETIME2(0),
    exit_time         DATETIME2(0),
    fare              DECIMAL(6,2),
    line_id           INT,
    duration_sec      INT,
    reject_reason     VARCHAR(100)  NOT NULL,
    rejected_at       DATETIME2     NOT NULL DEFAULT SYSDATETIME()
);

INSERT INTO stg.rejected_journeys (journey_id, card_id, entry_station_id, exit_station_id,
                                   entry_time, exit_time, fare, line_id,
                                   duration_sec, reject_reason)
SELECT journey_id, card_id, entry_station_id, exit_station_id,
       entry_time, exit_time, fare, line_id,
       DATEDIFF(SECOND, entry_time, exit_time),
       CASE WHEN DATEDIFF(SECOND, entry_time, exit_time) < 0
            THEN 'Exit time before entry time'
            ELSE 'Journey under 60 seconds'
       END
FROM raw.journeys
WHERE exit_time IS NOT NULL
  AND DATEDIFF(SECOND, entry_time, exit_time) < 60;
GO


/* ------------------------------------------------------------------
   4. JOURNEYS: clean journeys with derived columns
   Excludes rejected journeys. Keeps incomplete journeys, flagged (DQ1).
   Adds the columns later phases need: date, hour, weekday, weekend and
   peak flags, duration.
   Expected: 21,496 - 12 = 21,484 rows, of which 634 incomplete
------------------------------------------------------------------- */
CREATE TABLE stg.journeys (
    journey_id        INT           PRIMARY KEY,
    card_id           INT           NOT NULL,
    entry_station_id  INT           NOT NULL,
    exit_station_id   INT           NULL,
    line_id           INT,
    entry_time        DATETIME2(0)  NOT NULL,
    exit_time         DATETIME2(0)  NULL,
    journey_date      DATE          NOT NULL,
    hour_of_day       TINYINT       NOT NULL,
    day_name          VARCHAR(10)   NOT NULL,
    is_weekend        BIT           NOT NULL,
    is_peak           BIT           NOT NULL,
    duration_min      DECIMAL(6,1)  NULL,     -- NULL for incomplete journeys
    fare              DECIMAL(6,2),
    is_incomplete     BIT           NOT NULL
);

INSERT INTO stg.journeys (journey_id, card_id, entry_station_id, exit_station_id, line_id,
                          entry_time, exit_time, journey_date, hour_of_day, day_name,
                          is_weekend, is_peak, duration_min, fare, is_incomplete)
SELECT j.journey_id,
       j.card_id,
       j.entry_station_id,
       j.exit_station_id,
       j.line_id,
       j.entry_time,
       j.exit_time,
       CAST(j.entry_time AS DATE),
       DATEPART(HOUR, j.entry_time),
       DATENAME(WEEKDAY, j.entry_time),
       CASE WHEN x.weekday_no >= 5 THEN 1 ELSE 0 END,
       CASE WHEN x.weekday_no < 5
             AND (   (x.entry_clock >= '06:30' AND x.entry_clock < '09:30')
                  OR (x.entry_clock >= '16:00' AND x.entry_clock < '19:00'))
            THEN 1 ELSE 0 END,
       CAST(DATEDIFF(SECOND, j.entry_time, j.exit_time) / 60.0 AS DECIMAL(6,1)),
       j.fare,
       CASE WHEN j.exit_station_id IS NULL THEN 1 ELSE 0 END
FROM raw.journeys j
CROSS APPLY (
    -- 0 = Monday ... 6 = Sunday (1 Jan 1900 was a Monday), so the result
    -- does not depend on the server's language or DATEFIRST setting
    SELECT DATEDIFF(DAY, '19000101', CAST(j.entry_time AS DATE)) % 7 AS weekday_no,
           CAST(j.entry_time AS TIME(0))                              AS entry_clock
) x
WHERE NOT EXISTS (SELECT 1 FROM stg.rejected_journeys r WHERE r.journey_id = j.journey_id);
GO


/* ------------------------------------------------------------------
   5. SERVICE: add delay
   delay_sec = actual - scheduled (negative = early).
   is_late_2min assumes "late" means more than 2 minutes behind.
------------------------------------------------------------------- */
CREATE TABLE stg.service (
    service_id      INT           PRIMARY KEY,
    line_id         INT,
    station_id      INT,
    scheduled_time  DATETIME2(0),
    actual_time     DATETIME2(0),
    service_date    DATE,
    delay_sec       INT,
    is_late_2min    BIT
);

INSERT INTO stg.service (service_id, line_id, station_id, scheduled_time, actual_time,
                         service_date, delay_sec, is_late_2min)
SELECT service_id, line_id, station_id, scheduled_time, actual_time,
       CAST(scheduled_time AS DATE),
       DATEDIFF(SECOND, scheduled_time, actual_time),
       CASE WHEN DATEDIFF(SECOND, scheduled_time, actual_time) > 120 THEN 1 ELSE 0 END
FROM raw.service;
GO


/* ------------------------------------------------------------------
   6. DISRUPTIONS: add duration
------------------------------------------------------------------- */
CREATE TABLE stg.disruptions (
    disruption_id    INT           PRIMARY KEY,
    line_id          INT,
    start_time       DATETIME2(0),
    end_time         DATETIME2(0),
    disruption_date  DATE,
    duration_min     INT,
    cause            VARCHAR(40),
    severity         VARCHAR(10)
);

INSERT INTO stg.disruptions (disruption_id, line_id, start_time, end_time,
                             disruption_date, duration_min, cause, severity)
SELECT disruption_id, line_id, start_time, end_time,
       CAST(start_time AS DATE),
       DATEDIFF(MINUTE, start_time, end_time),
       TRIM(cause),
       TRIM(severity)
FROM raw.disruptions;
GO


/* ------------------------------------------------------------------
   7. RECONCILIATION: no row lost or invented
   journeys: raw = staged + rejected
   taps:     raw = staged + duplicates removed (25 from DQ2)
------------------------------------------------------------------- */
WITH counts AS (
    SELECT
        (SELECT COUNT(*) FROM raw.journeys)          AS raw_journeys,
        (SELECT COUNT(*) FROM stg.journeys)          AS stg_journeys,
        (SELECT COUNT(*) FROM stg.rejected_journeys) AS rejected_journeys,
        (SELECT COUNT(*) FROM raw.taps)              AS raw_taps,
        (SELECT COUNT(*) FROM stg.taps)              AS stg_taps
)
SELECT 'journeys' AS table_name,
       raw_journeys AS raw_rows,
       stg_journeys AS stg_rows,
       rejected_journeys AS removed_or_rejected,
       CASE WHEN raw_journeys = stg_journeys + rejected_journeys
            THEN 'OK' ELSE 'MISMATCH' END AS status
FROM counts
UNION ALL
SELECT 'taps',
       raw_taps,
       stg_taps,
       raw_taps - stg_taps,
       CASE WHEN raw_taps - stg_taps = 25 THEN 'OK' ELSE 'CHECK' END
FROM counts;
GO


/* ------------------------------------------------------------------
   8. DATA QUALITY AFTER CLEANING
   The same checks as Phase 2, run on the stg tables and stored in
   audit.dq_report with table_name 'stg.<table>', so the results can
   be compared with the raw run.
------------------------------------------------------------------- */

-- DQ1  incomplete journeys (kept on purpose, so this stays at 634)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ1', 'Completeness', 'Incomplete journeys (no tap OUT)', 'stg.journeys',
       SUM(CASE WHEN exit_station_id IS NULL THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN exit_station_id IS NULL THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM stg.journeys;

-- DQ2  duplicate taps (expected 0)
WITH taps_with_prev AS (
    SELECT tap_time,
           LAG(tap_time) OVER (PARTITION BY card_id, station_id, tap_type
                               ORDER BY tap_time) AS prev_tap_time
    FROM stg.taps
)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ2', 'Uniqueness', 'Duplicate taps (within 10 seconds)', 'stg.taps',
       SUM(CASE WHEN DATEDIFF(SECOND, prev_tap_time, tap_time) < 10 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN DATEDIFF(SECOND, prev_tap_time, tap_time) < 10 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM taps_with_prev;

-- DQ3a / DQ3b  impossible journey times (expected 0 and 0)
WITH journey_times AS (
    SELECT DATEDIFF(SECOND, entry_time, exit_time) AS duration_sec
    FROM stg.journeys
    WHERE exit_time IS NOT NULL
)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ3a', 'Validity', 'Exit time before entry time', 'stg.journeys',
       SUM(CASE WHEN duration_sec < 0 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN duration_sec < 0 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM journey_times
UNION ALL
SELECT 'DQ3b', 'Validity', 'Impossible journeys (0-59 seconds)', 'stg.journeys',
       SUM(CASE WHEN duration_sec BETWEEN 0 AND 59 THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN duration_sec BETWEEN 0 AND 59 THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM journey_times;

-- DQ4  orphan station IDs (expected 0)
INSERT INTO audit.dq_report (check_id, dimension, issue, table_name, rows_affected, total_rows, pct_of_table)
SELECT 'DQ4', 'Integrity', 'Orphan station IDs (entry or exit)', 'stg.journeys',
       SUM(CASE WHEN s_in.station_id IS NULL
                  OR (j.exit_station_id IS NOT NULL AND s_out.station_id IS NULL)
                THEN 1 ELSE 0 END),
       COUNT(*),
       CAST(SUM(CASE WHEN s_in.station_id IS NULL
                       OR (j.exit_station_id IS NOT NULL AND s_out.station_id IS NULL)
                     THEN 1 ELSE 0 END) * 100.0
            / NULLIF(COUNT(*), 0) AS DECIMAL(5,2))
FROM stg.journeys j
LEFT JOIN stg.stations s_in  ON j.entry_station_id = s_in.station_id
LEFT JOIN stg.stations s_out ON j.exit_station_id  = s_out.station_id;
GO


/* ------------------------------------------------------------------
   9. BEFORE vs AFTER: latest raw result next to latest stg result
------------------------------------------------------------------- */
WITH latest AS (
    SELECT check_id, issue, table_name, rows_affected, pct_of_table,
           CASE WHEN table_name LIKE 'stg.%' THEN 'after' ELSE 'before' END AS stage,
           ROW_NUMBER() OVER (PARTITION BY check_id,
                                           CASE WHEN table_name LIKE 'stg.%' THEN 1 ELSE 0 END
                              ORDER BY run_at DESC) AS rn
    FROM audit.dq_report
)
SELECT b.check_id,
       b.issue,
       b.rows_affected AS before_raw,
       a.rows_affected AS after_stg,
       CASE WHEN b.check_id = 'DQ1' THEN 'Kept and flagged (is_incomplete)'
            WHEN a.rows_affected = 0 THEN 'Fixed'
            ELSE 'Still present: review' END AS outcome
FROM latest b
JOIN latest a ON a.check_id = b.check_id AND a.stage = 'after' AND a.rn = 1
WHERE b.stage = 'before' AND b.rn = 1
ORDER BY b.check_id;

/* Finding (expected; confirm with your run):
   DQ1  634 -> 634  kept by design and flagged is_incomplete = 1
   DQ2   25 ->   0  duplicate taps removed
   DQ3a   0 ->   0
   DQ3b  12 ->   0  impossible journeys moved to stg.rejected_journeys
   DQ4    0 ->   0
   stg.journeys 21,484 rows + 12 rejected = 21,496 raw rows
   stg.taps     42,358 rows + 25 removed  = 42,383 raw rows */
