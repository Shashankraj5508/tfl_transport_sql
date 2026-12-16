# TfL Transport Analysis (SQL Server)

An end-to-end SQL Server project on fictional TfL-style transport data: loading raw data, auditing its quality, cleaning it, modelling it as a star schema, answering business questions with advanced SQL, and presenting the results in Tableau.

> 🚧 **Work in progress:** phases are added as they are completed.

## Dataset

Fictional practice data covering **1 January – 31 March 2026**. Station names are real; all journeys, fares, delays and disruptions are made up. This project is not affiliated with Transport for London.

| Table | Rows | Description |
|---|---|---|
| stations | 28 | Station name, zone and borough |
| lines | 7 | Line name and mode |
| cards | 450 | Card type (Adult, Student, Child, Freedom Pass) and registration date |
| journeys | 21,496 | Entry and exit station, entry and exit time, fare, line |
| taps | 42,383 | Every tap in and tap out, with payment type |
| disruptions | 75 | Line disruptions with cause and severity |
| service | 22,680 | Scheduled vs actual train times by line and station |

## Architecture

Data moves through separate schemas, so every number can be traced back to its source:

```
raw (as loaded)  →  stg (cleaned)  →  dw (star schema)  →  Tableau
          ↘ audit (load log, data quality results)
```

## Progress

| Phase | Script | Status |
|---|---|---|
| 1. Load raw data | `01_load_raw.sql` | ✅ Done |
| 2. Data quality audit | `02_data_quality.sql` | ✅ Done |
| 3. Cleaning and staging | `03_staging.sql` | ✅ Done |
| 4. Star schema | `04_warehouse.sql` | ✅ Done |
| 5. Business analysis | `05_analysis/` | 🟡 Demand done; revenue, customers and service next |
| 6. Pipeline and performance | `06_pipeline.sql` | ⬜ |
| 7. Tableau dashboard | link to follow | ⬜ |
| 8. Findings and write-up | this README | ⬜ |

## Phase 1: Load raw data

`01_load_raw.sql` creates the `tfl_practice` database and the `raw`, `stg`, `dw` and `audit` schemas, loads all seven tables into `raw`, and records rows expected vs rows loaded in `audit.load_log`. All seven tables load with matching row counts.

## Phase 2: Data quality audit

`02_data_quality.sql` measures data quality before any cleaning and stores each result in `audit.dq_report`, with a timestamp so later runs can be compared.

| Check | Dimension | Issue | Rows affected | % | Decision |
|---|---|---|---|---|---|
| DQ1 | Completeness | Incomplete journeys (no tap out) | 634 | 2.95% of journeys | Keep and flag as incomplete; £5,880.60 charged, mostly the £9.90 maximum fare |
| DQ2 | Uniqueness | Duplicate taps within 10 seconds | 25 | 0.06% of taps | Remove the repeat taps in staging |
| DQ3a | Validity | Exit time before entry time | 0 | 0% | No action |
| DQ3b | Validity | Journeys under 60 seconds | 12 | 0.06% of completed journeys | Exclude from journey-time analysis; keep in a rejected table |
| DQ4 | Integrity | Station IDs not in the stations table | 0 | 0% | No action; check kept for future loads |
| DQ5 | Validity | Overlapping disruptions on the same line | 2 | 2.67% of disruptions | Keep both; count overlapping line time once |

**Notable detail:** of the 634 incomplete journeys, 594 were charged the £9.90 maximum fare (501 on Adult cards, 93 on Student cards). The other 40 were charged £0.00 because they were made on Freedom Pass (29) and Child (11) cards, which travel free.

**Impossible journey times:** the 12 journeys under 60 seconds connect stations far apart, for example Romford → Liverpool Street in 49 seconds, which points to timestamp errors.

**Overlapping disruptions:** on 3 February 2026, District line disruption 60 (13:15–13:38, signal failure) lies entirely inside disruption 66 (13:00–13:54, signal failure). The data has no location field, so it cannot show whether this is one incident recorded twice or two separate failures on different parts of the line. Line disruption time is counted once (54 minutes, not 77), which is correct either way; the incident count is reported as recorded and flagged as a possible duplicate.

## Phase 3: Cleaning and staging

`03_staging.sql` fixes the issues found in Phase 2 and builds clean copies of every table in the `stg` schema. The `raw` tables are never changed.

| Issue | Decision | Before (raw) | After (stg) |
|---|---|---|---|
| DQ1 Incomplete journeys | Kept and flagged with `is_incomplete` | 634 | 634 |
| DQ2 Duplicate taps | Repeat tap removed, first tap kept | 25 | 0 |
| DQ3a Exit before entry | n/a | 0 | 0 |
| DQ3b Journeys under 60 seconds | Moved to `stg.rejected_journeys` with a reason | 12 | 0 |
| DQ4 Orphan station IDs | n/a | 0 | 0 |
| DQ5 Overlapping disruptions | Kept; overlapping time counted once | 2 | 2 |

**Reconciliation:** no row is lost or invented.

| Table | Raw rows | Staged rows | Removed or rejected | Status |
|---|---|---|---|---|
| journeys | 21,496 | 21,484 | 12 | OK |
| taps | 42,383 | 42,358 | 25 | OK |

**New columns for analysis:** `stg.journeys` adds journey date, hour, day name, weekend and peak flags, and journey time in minutes; `stg.service` adds the delay against the timetable and a late flag; `stg.disruptions` adds the duration.

**Assumptions:** peak = weekdays 06:30–09:30 and 16:00–19:00 (by entry time); a service is late when it runs more than 2 minutes behind schedule.

## Phase 4: Star schema

`04_warehouse.sql` models the clean `stg` tables as a star schema in the `dw` schema: fact tables for the events, dimension tables for the things that describe them.

```
                 dim_date
                    |
 dim_card ---- fact_journey ---- dim_station (entry and exit)
                    |
                 dim_line

 fact_service and fact_disruption share dim_date and dim_line
```

| Table | Grain | Rows | Key contents |
|---|---|---|---|
| `fact_journey` | one journey | 21,484 | fare, journey time, peak, incomplete and disrupted flags |
| `fact_service` | one scheduled train | 22,680 | delay, late flag (over 2 minutes), peak and disrupted flags |
| `fact_disruption` | one disruption | 75 | duration, cause, severity |
| `dim_date` | one day | 90 | weekday, weekend, week start, month, quarter |
| `dim_station` | one station | 28 | name, zone, borough |
| `dim_line` | one line | 7 | name, mode |
| `dim_card` | one card | 450 | card type, concession flag, payment type |

**Design choices:**

- **Calendar table built with a recursive CTE,** one row for every day in the data range, including days with no journeys.
- **Shared dimensions:** all three fact tables use the same date and line dimensions, so journeys, train performance and disruptions can be compared on the same day and line.
- **`dim_station` is joined twice** to `fact_journey`, once for the entry station and once for the exit station.
- **Foreign keys on every fact table,** so a fact row cannot point to a date, station, line or card that does not exist.
- **Language-independent dates:** weekday and month names use `CHOOSE()` rather than `DATENAME()`, so results do not depend on the server's language setting.
- **Disruption flags:** a train or journey is flagged `is_disrupted` when it falls inside a disruption on its line. `EXISTS` counts a row once even when two disruptions overlap (DQ5). 306 trains (1.35%) and 259 journeys (1.21%) are flagged.
- **Reporting view:** `dw.vw_journey_detail` joins the journey fact to its dimensions, so Tableau sees names instead of IDs.

A reconciliation check at the end confirms every staged row reached the warehouse.

## Phase 5: Business analysis

Eighteen business questions in four themes, each answered on the `dw` star schema. Every query states its assumptions in a header and ends with a one-line finding.

| Theme | Asked by | Questions | Status |
|---|---|---|---|
| Demand | Planning team | D1–D5 | ✅ Done |
| Revenue | Finance team | R1–R4 | ⬜ |
| Customers | Customer and marketing team | C1–C4 | ⬜ |
| Service performance | Operations team | S1–S5 | ⬜ |

### Demand: where and when do people travel?

| # | Question | Technique |
|---|---|---|
| D1 | Which 10 stations have the most entries, and what share of all journeys do they carry? | `SUM(COUNT(*)) OVER ()` for % of total; running total with `ROWS UNBOUNDED PRECEDING` |
| D2 | How does demand change by hour, on weekdays vs weekends? | Averages per day, with day counts from the calendar table |
| D3 | What is each station's busiest 15-minute window on a weekday? | Time bucketing with `TIMEFROMPARTS`; `DENSE_RANK` per station |
| D4 | Which 20 origin–destination pairs are travelled most in the weekday morning peak? | `dim_station` joined twice (entry and exit) |
| D5 | Which line carries the most journeys, and how did each line change month on month? | Journeys per day by month; `LAG` for the change from the previous month |

**Busiest stations (D1):** the 10 busiest of 28 stations carry **57.55%** of all entries. Stratford is the busiest, with 1,736 entries (8.08%), followed by King's Cross St. Pancras (6.38%) and Euston (5.90%).

**Demand by hour (D2):** weekdays have two sharp commuter peaks, about **63 journeys per weekday** at 08:00–09:00 (62 at 07:00–08:00) and about 60 an hour at 17:00–19:00. By 09:00 demand has already fallen to 5 an hour. Weekends have no peaks; demand is spread through the middle of the day, highest at 12:00 (6.3 per weekend day). At 08:00 a weekday is about **25 times busier** than a weekend day, but between 10:00 and 16:00 a weekend day is busier than a weekday.

**Top morning routes (D4):** the busiest weekday morning-peak journey is **London Bridge → Waterloo** (193 journeys), almost level with Stratford → Bank (192) and Brixton → Victoria (189). Heathrow Terminals 2 & 3 → Canary Wharf (zone 6 to zone 2) is the longest of the top routes and has the highest average fare, £7.26.

**Journeys by line (D5):** the Victoria line carries the most journeys, 5,690 (26.5% of the total), followed by Central (3,971) and Northern (3,693). **Every line fell from January to February**, by between 8% (Victoria) and 24% (District), measured as journeys per day. In March every line stayed roughly level (−3% to +1.5%). Across the network, journeys per day dropped 13% from January (261) to February (227) and then held steady in March (227). A one-off drop that does not recover fits a change in travel habits after January, such as a shift to hybrid working, rather than a short-term dip; C2 tests this directly.

| Line | Jan per day | Feb per day | Mar per day | Jan→Feb | Feb→Mar |
|---|---|---|---|---|---|
| Victoria | 67.0 | 61.5 | 61.1 | −8.22% | −0.65% |
| Central | 47.0 | 42.3 | 42.9 | −10.03% | +1.46% |
| Northern | 46.5 | 38.0 | 38.4 | −18.33% | +1.03% |
| Elizabeth line | 41.3 | 35.7 | 34.6 | −13.66% | −3.08% |
| Jubilee | 39.8 | 34.7 | 35.1 | −12.72% | +1.01% |
| District | 15.0 | 11.4 | 11.4 | −24.45% | −0.02% |
| DLR | 4.5 | 3.6 | 3.5 | −20.13% | −2.52% |

**Busiest 15 minutes (D3):** the most crowded moment is **Stratford at 08:00–08:15**, with about 2.1 entries per weekday, followed by Brixton at 07:45–08:00 (2.0).

| Busiest window | Stations |
|---|---|
| Morning, 07:30–08:15 | 18 (most often 08:00–08:15: 10 stations) |
| Evening, 17:45–18:30 | 10 |
| Tied, morning and evening | 1 (Shepherd's Bush, 07:45 and 17:45) |

Shepherd's Bush appears in both rows, so the 28 stations are counted as 17 morning, 10 evening and 1 tied. Planning staff around one network-wide peak would under-serve the 10 stations that are busiest in the evening; each station's own peak should drive its staffing. Counts are small because the dataset is a 450-card sample; the timing pattern is the finding.

**Judgement calls that changed the results:**

- **Compare like with like.** The data covers 64 weekdays but only 26 weekend days, so weekday and weekend demand are compared as averages per day, not totals.
- **Count days from the calendar, not from the data.** A first version of D5 counted only the days that had journeys. For the DLR in February that gave 26 days instead of 28, because nobody travelled on the line on 2 days, so its daily average was overstated by about 7.5% (101 ÷ 26 = 3.88 instead of 101 ÷ 28 = 3.61). Day counts now come from `dim_date`, so a day with no journeys still counts.
- **Keep ties visible.** `DENSE_RANK` rather than `ROW_NUMBER`, so a station with two equally busy windows shows both.
- **Missing is not zero.** January has no previous month, so its month-on-month change is `NULL`, not growth from 0 (`LAG` with no default value).

## How to run

Run the scripts in order in SQL Server Management Studio (or with `sqlcmd`):

1. `01_load_raw.sql`
2. `02_data_quality.sql`
3. `03_staging.sql`
4. `04_warehouse.sql`
5. The scripts in `05_analysis/`, in any order (each question runs on its own)

`01_load_raw.sql` is about 5.5 MB. If SSMS is slow to open it, run:

```
sqlcmd -S localhost\SQLEXPRESS -E -i 01_load_raw.sql
```

## Tools

Microsoft SQL Server (T-SQL), SQL Server Management Studio, Tableau Public.

**SQL techniques so far:** CTEs (including recursive), window functions (`LAG`, `ROW_NUMBER`, `DENSE_RANK`, `RANK`, running totals with `ROWS UNBOUNDED PRECEDING`), time bucketing with `TIMEFROMPARTS`, conditional aggregation, self-joins, anti-joins (`LEFT JOIN … IS NULL`, `NOT EXISTS`), time-range joins for overlapping intervals, `CROSS APPLY` / `OUTER APPLY`, schemas, primary and foreign keys, views, and row-count reconciliation.
