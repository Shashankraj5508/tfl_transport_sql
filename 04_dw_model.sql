/*
=====================================================================
 TfL Transport Analysis | 04_dw_model.sql             (Phase 4)
---------------------------------------------------------------------
 Purpose : Turn the clean stg tables into a star schema in the dw
           schema, ready for analysis (Phase 5) and Tableau (Phase 7).
           Dimensions describe things (dates, stations, lines, cards);
           facts record events (journeys, services, disruptions).
 Input   : stg.* tables (03_staging.sql)
 Output  : dw.dim_date, dw.dim_station, dw.dim_line, dw.dim_card,
           dw.fact_journey, dw.fact_service, dw.fact_disruption,
           dw.vw_journey_detail
 Run     : after 03_staging.sql; safe to re-run (dw tables are
           dropped and rebuilt each time)

 Design decisions
   - Keys: stations, lines and cards keep their source IDs as keys
     (they are already unique and stable). Dates use an integer
     date_key in YYYYMMDD form, e.g. 20260114.
   - dim_date is built with a recursive CTE so it has one row for
     EVERY day in the data range, including days with no journeys.
   - Weekday and month names come from CHOOSE(), so they do not
     depend on the server's language setting (DATENAME does).
   - Foreign keys on every fact table: a fact row cannot point to a
     station, line, card or date that does not exist.
   - Peak = weekdays 06:30-09:30 and 16:00-19:00, except bank
     holidays, which are off-peak (TfL charges off-peak fares all day).
     stg.journeys does not know about bank holidays, so is_peak is
     corrected here using dim_date.is_bank_holiday.
   - is_disrupted = 1 when a service or journey falls inside a
     disruption on the same line (start <= time < end). EXISTS counts
     a row once even when two disruptions overlap (DQ5).
=====================================================================
*/

USE tfl_practice;
GO

-- Facts first, because they reference the dimensions
DROP VIEW  IF EXISTS dw.vw_journey_detail;
DROP TABLE IF EXISTS dw.fact_journey, dw.fact_service, dw.fact_disruption;
DROP TABLE IF EXISTS dw.dim_date, dw.dim_station, dw.dim_line, dw.dim_card;
GO


/* ------------------------------------------------------------------
   1. DIM_DATE: one row per calendar day
   Range = first to last date found in journeys, service and
   disruptions, so every fact row has a matching date.
   Expected: 90 rows (1 Jan - 31 Mar 2026), 1 bank holiday (1 Jan).
   The list covers all of 2026, so later months load correctly.
------------------------------------------------------------------- */
CREATE TABLE dw.dim_date (
    date_key      INT          PRIMARY KEY,   -- YYYYMMDD
    full_date     DATE         NOT NULL UNIQUE,
    day_of_month  TINYINT      NOT NULL,
    weekday_no    TINYINT      NOT NULL,      -- 0 = Monday ... 6 = Sunday
    day_name      VARCHAR(10)  NOT NULL,
    is_weekend    BIT          NOT NULL,
    week_start    DATE         NOT NULL,      -- the Monday of that week
    month_no      TINYINT      NOT NULL,
    month_name    VARCHAR(10)  NOT NULL,
    quarter_no    TINYINT      NOT NULL,
    year_no       SMALLINT     NOT NULL,
    is_bank_holiday BIT        NOT NULL DEFAULT 0   -- England and Wales bank holidays
);
GO

DECLARE @start_date DATE, @end_date DATE;

SELECT @start_date = MIN(d), @end_date = MAX(d)
FROM (
    SELECT journey_date    AS d FROM stg.journeys
    UNION ALL
    SELECT service_date         FROM stg.service
    UNION ALL
    SELECT disruption_date      FROM stg.disruptions
    UNION ALL
    SELECT CAST(end_time AS DATE) FROM stg.disruptions   -- a disruption may end the next day
) all_dates;

WITH dates AS (
    SELECT @start_date AS d                 -- anchor: the first day
    UNION ALL
    SELECT DATEADD(DAY, 1, d)               -- recursive step: the next day
    FROM dates
    WHERE d < @end_date                     -- stop at the last day
)
INSERT INTO dw.dim_date (date_key, full_date, day_of_month, weekday_no, day_name, is_weekend,
                         week_start, month_no, month_name, quarter_no, year_no, is_bank_holiday)
SELECT YEAR(d) * 10000 + MONTH(d) * 100 + DAY(d),
       d,
       DAY(d),
       x.weekday_no,
       CHOOSE(x.weekday_no + 1, 'Monday', 'Tuesday', 'Wednesday', 'Thursday',
                                'Friday', 'Saturday', 'Sunday'),
       CASE WHEN x.weekday_no >= 5 THEN 1 ELSE 0 END,
       DATEADD(DAY, -x.weekday_no, d),
       MONTH(d),
       CHOOSE(MONTH(d), 'January', 'February', 'March', 'April', 'May', 'June', 'July',
                        'August', 'September', 'October', 'November', 'December'),
       DATEPART(QUARTER, d),
       YEAR(d),
       CASE WHEN d IN ('2026-01-01',   -- New Year's Day
                       '2026-04-03',   -- Good Friday
                       '2026-04-06',   -- Easter Monday
                       '2026-05-04',   -- Early May bank holiday
                       '2026-05-25',   -- Spring bank holiday
                       '2026-08-31',   -- Summer bank holiday
                       '2026-12-25',   -- Christmas Day
                       '2026-12-28')   -- Boxing Day (substitute, 26 Dec is a Saturday)
            THEN 1 ELSE 0 END
FROM dates
CROSS APPLY (
    -- 1 Jan 1900 was a Monday, so this gives 0 = Monday ... 6 = Sunday
    SELECT DATEDIFF(DAY, '19000101', d) % 7 AS weekday_no
) x
OPTION (MAXRECURSION 0);   -- the default limit is 100 levels; a longer range would fail without this
GO


/* ------------------------------------------------------------------
   2. DIM_STATION, DIM_LINE
------------------------------------------------------------------- */
CREATE TABLE dw.dim_station (
    station_id    INT          PRIMARY KEY,
    station_name  VARCHAR(60)  NOT NULL,
    zone          INT,
    borough       VARCHAR(40)
);

INSERT INTO dw.dim_station (station_id, station_name, zone, borough)
SELECT station_id, station_name, zone, borough
FROM stg.stations;


CREATE TABLE dw.dim_line (
    line_id    INT          PRIMARY KEY,
    line_name  VARCHAR(30)  NOT NULL,
    mode       VARCHAR(20)
);

INSERT INTO dw.dim_line (line_id, line_name, mode)
SELECT line_id, line_name, mode
FROM stg.lines;
GO


/* ------------------------------------------------------------------
   3. DIM_CARD
   Adds is_concession (Freedom Pass and Child travel free) and the
   card's payment type, taken from its taps (a card always uses the
   same payment type in this data).
------------------------------------------------------------------- */
CREATE TABLE dw.dim_card (
    card_id          INT          PRIMARY KEY,
    card_type        VARCHAR(20)  NOT NULL,
    is_concession    BIT          NOT NULL,
    payment_type     VARCHAR(15)  NULL,       -- NULL if the card never tapped
    registered_date  DATE
);

INSERT INTO dw.dim_card (card_id, card_type, is_concession, payment_type, registered_date)
SELECT c.card_id,
       c.card_type,
       CASE WHEN c.card_type IN ('Freedom Pass', 'Child') THEN 1 ELSE 0 END,
       p.payment_type,
       c.registered_date
FROM stg.cards c
OUTER APPLY (
    SELECT TOP (1) t.payment_type
    FROM stg.taps t
    WHERE t.card_id = c.card_id
    ORDER BY t.tap_time
) p;
GO


/* ------------------------------------------------------------------
   4. FACT_JOURNEY: one row per journey (grain = journey)
   is_peak from stg is switched off on bank holidays.
   Expected: 21,484 rows, of which 634 incomplete; 286 journeys on
   1 January moved from peak to off-peak
------------------------------------------------------------------- */
CREATE TABLE dw.fact_journey (
    journey_id        INT           PRIMARY KEY,
    date_key          INT           NOT NULL REFERENCES dw.dim_date (date_key),
    card_id           INT           NOT NULL REFERENCES dw.dim_card (card_id),
    entry_station_id  INT           NOT NULL REFERENCES dw.dim_station (station_id),
    exit_station_id   INT           NULL     REFERENCES dw.dim_station (station_id),
    line_id           INT           NULL     REFERENCES dw.dim_line (line_id),
    entry_time        DATETIME2(0)  NOT NULL,
    exit_time         DATETIME2(0)  NULL,
    hour_of_day       TINYINT       NOT NULL,
    is_peak           BIT           NOT NULL,
    duration_min      DECIMAL(6,1)  NULL,     -- NULL for incomplete journeys
    fare              DECIMAL(6,2)  NOT NULL,
    is_incomplete     BIT           NOT NULL,
    is_disrupted      BIT           NOT NULL  -- entered during a disruption on its line
);

INSERT INTO dw.fact_journey (journey_id, date_key, card_id, entry_station_id, exit_station_id,
                             line_id, entry_time, exit_time, hour_of_day, is_peak,
                             duration_min, fare, is_incomplete, is_disrupted)
SELECT j.journey_id,
       d.date_key,
       j.card_id,
       j.entry_station_id,
       j.exit_station_id,
       j.line_id,
       j.entry_time,
       j.exit_time,
       j.hour_of_day,
       CASE WHEN j.is_peak = 1 AND d.is_bank_holiday = 0 THEN 1 ELSE 0 END,  -- bank holidays are off-peak
       j.duration_min,
       j.fare,
       j.is_incomplete,
       CASE WHEN EXISTS (SELECT 1
                         FROM stg.disruptions r
                         WHERE r.line_id = j.line_id
                           AND j.entry_time >= r.start_time
                           AND j.entry_time <  r.end_time)
            THEN 1 ELSE 0 END
FROM stg.journeys j
JOIN dw.dim_date d ON d.full_date = j.journey_date;
GO


/* ------------------------------------------------------------------
   5. FACT_SERVICE: one row per scheduled service (grain = service)
   is_peak uses the same rule as journeys, on the scheduled time,
   and is 0 on bank holidays (84 trains on 1 January).
   is_disrupted: scheduled inside a disruption on the same line.
   Expected: 22,680 rows
------------------------------------------------------------------- */
CREATE TABLE dw.fact_service (
    service_id      INT           PRIMARY KEY,
    date_key        INT           NOT NULL REFERENCES dw.dim_date (date_key),
    line_id         INT           NOT NULL REFERENCES dw.dim_line (line_id),
    station_id      INT           NOT NULL REFERENCES dw.dim_station (station_id),
    scheduled_time  DATETIME2(0)  NOT NULL,
    actual_time     DATETIME2(0)  NOT NULL,
    hour_of_day     TINYINT       NOT NULL,
    is_peak         BIT           NOT NULL,
    delay_sec       INT           NOT NULL,   -- negative = early
    is_late_2min    BIT           NOT NULL,
    is_disrupted    BIT           NOT NULL   -- scheduled during a disruption on its line
);

INSERT INTO dw.fact_service (service_id, date_key, line_id, station_id, scheduled_time,
                             actual_time, hour_of_day, is_peak, delay_sec, is_late_2min,
                             is_disrupted)
SELECT s.service_id,
       d.date_key,
       s.line_id,
       s.station_id,
       s.scheduled_time,
       s.actual_time,
       DATEPART(HOUR, s.scheduled_time),
       CASE WHEN d.weekday_no < 5
             AND d.is_bank_holiday = 0                       -- bank holidays are off-peak
             AND (   (x.sched_clock >= '06:30' AND x.sched_clock < '09:30')
                  OR (x.sched_clock >= '16:00' AND x.sched_clock < '19:00'))
            THEN 1 ELSE 0 END,
       s.delay_sec,
       s.is_late_2min,
       CASE WHEN EXISTS (SELECT 1
                         FROM stg.disruptions r
                         WHERE r.line_id = s.line_id
                           AND s.scheduled_time >= r.start_time
                           AND s.scheduled_time <  r.end_time)
            THEN 1 ELSE 0 END
FROM stg.service s
JOIN dw.dim_date d ON d.full_date = s.service_date
CROSS APPLY (SELECT CAST(s.scheduled_time AS TIME(0)) AS sched_clock) x;
GO


/* ------------------------------------------------------------------
   6. FACT_DISRUPTION: one row per disruption (grain = disruption)
   date_key = the day the disruption started.
   Expected: 75 rows
------------------------------------------------------------------- */
CREATE TABLE dw.fact_disruption (
    disruption_id  INT           PRIMARY KEY,
    date_key       INT           NOT NULL REFERENCES dw.dim_date (date_key),
    line_id        INT           NOT NULL REFERENCES dw.dim_line (line_id),
    start_time     DATETIME2(0)  NOT NULL,
    end_time       DATETIME2(0)  NOT NULL,
    duration_min   INT           NOT NULL,
    cause          VARCHAR(40),
    severity       VARCHAR(10)
);

INSERT INTO dw.fact_disruption (disruption_id, date_key, line_id, start_time, end_time,
                                duration_min, cause, severity)
SELECT r.disruption_id,
       d.date_key,
       r.line_id,
       r.start_time,
       r.end_time,
       r.duration_min,
       r.cause,
       r.severity
FROM stg.disruptions r
JOIN dw.dim_date d ON d.full_date = r.disruption_date;
GO


/* ------------------------------------------------------------------
   7. VIEW FOR REPORTING (used by Tableau in Phase 7)
   Journeys with names instead of IDs. LEFT JOINs so incomplete
   journeys (no exit station) and journeys without a line stay in.
------------------------------------------------------------------- */
CREATE OR ALTER VIEW dw.vw_journey_detail AS
SELECT f.journey_id,
       d.full_date,
       d.day_name,
       d.is_weekend,
       d.month_name,
       d.is_bank_holiday,
       f.hour_of_day,
       f.is_peak,
       c.card_type,
       c.is_concession,
       c.payment_type,
       s_in.station_name  AS entry_station,
       s_in.zone          AS entry_zone,
       s_in.borough       AS entry_borough,
       s_out.station_name AS exit_station,
       s_out.zone         AS exit_zone,
       l.line_name,
       l.mode,
       f.entry_time,
       f.exit_time,
       f.duration_min,
       f.fare,
       f.is_incomplete,
       f.is_disrupted
FROM dw.fact_journey f
JOIN dw.dim_date         d     ON f.date_key         = d.date_key
JOIN dw.dim_card         c     ON f.card_id          = c.card_id
JOIN dw.dim_station      s_in  ON f.entry_station_id = s_in.station_id
LEFT JOIN dw.dim_station s_out ON f.exit_station_id  = s_out.station_id
LEFT JOIN dw.dim_line    l     ON f.line_id          = l.line_id;
GO


/* ------------------------------------------------------------------
   8. RECONCILIATION: every stg row reached the dw layer
------------------------------------------------------------------- */
SELECT 'dim_date' AS dw_table,
       (SELECT DATEDIFF(DAY, MIN(full_date), MAX(full_date)) + 1 FROM dw.dim_date) AS expected_rows,
       (SELECT COUNT(*) FROM dw.dim_date) AS dw_rows
UNION ALL SELECT 'dim_station',     (SELECT COUNT(*) FROM stg.stations),    (SELECT COUNT(*) FROM dw.dim_station)
UNION ALL SELECT 'dim_line',        (SELECT COUNT(*) FROM stg.lines),       (SELECT COUNT(*) FROM dw.dim_line)
UNION ALL SELECT 'dim_card',        (SELECT COUNT(*) FROM stg.cards),       (SELECT COUNT(*) FROM dw.dim_card)
UNION ALL SELECT 'fact_journey',    (SELECT COUNT(*) FROM stg.journeys),    (SELECT COUNT(*) FROM dw.fact_journey)
UNION ALL SELECT 'fact_service',    (SELECT COUNT(*) FROM stg.service),     (SELECT COUNT(*) FROM dw.fact_service)
UNION ALL SELECT 'fact_disruption', (SELECT COUNT(*) FROM stg.disruptions), (SELECT COUNT(*) FROM dw.fact_disruption);

-- The reporting view must have exactly one row per journey
SELECT (SELECT COUNT(*) FROM dw.fact_journey)      AS fact_rows,
       (SELECT COUNT(*) FROM dw.vw_journey_detail) AS view_rows;

-- How many services and journeys fall inside a disruption
SELECT 'fact_service' AS fact_table,
       SUM(CAST(is_disrupted AS INT)) AS disrupted_rows,
       COUNT(*) AS total_rows,
       CAST(SUM(CAST(is_disrupted AS INT)) * 100.0 / COUNT(*) AS DECIMAL(5,2)) AS disrupted_pct
FROM dw.fact_service
UNION ALL
SELECT 'fact_journey',
       SUM(CAST(is_disrupted AS INT)),
       COUNT(*),
       CAST(SUM(CAST(is_disrupted AS INT)) * 100.0 / COUNT(*) AS DECIMAL(5,2))
FROM dw.fact_journey;

-- No peak journeys or services on a bank holiday
SELECT 'fact_journey' AS fact_table,
       SUM(CAST(f.is_peak AS INT)) AS peak_rows_on_bank_holidays
FROM dw.fact_journey f
JOIN dw.dim_date d ON d.date_key = f.date_key
WHERE d.is_bank_holiday = 1
UNION ALL
SELECT 'fact_service',
       SUM(CAST(f.is_peak AS INT))
FROM dw.fact_service f
JOIN dw.dim_date d ON d.date_key = f.date_key
WHERE d.is_bank_holiday = 1;
GO

/* Expected
   dim_date 90 | dim_station 28 | dim_line 7 | dim_card 450
   fact_journey 21,484 | fact_service 22,680 | fact_disruption 75
   view_rows = fact_rows = 21,484
   disrupted: fact_service 306 of 22,680 (1.35%)
              fact_journey 259 of 21,484 (1.21%)
   peak rows on bank holidays: 0 in both fact tables
   (339 journeys and 252 services on 1 January, all off-peak) */
