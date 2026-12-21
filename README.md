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
| 4. Star schema | `04_dw_model.sql` | ✅ Done |
| 5. Business analysis | `05_analysis.sql` | ✅ Done |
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

`04_dw_model.sql` models the clean `stg` tables as a star schema in the `dw` schema: fact tables for the events, dimension tables for the things that describe them.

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
| `dim_date` | one day | 90 | weekday, weekend, bank holiday, week start, month, quarter |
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
| Revenue | Finance team | R1–R4 | ✅ Done |
| Customers | Customer and marketing team | C1–C4 | ✅ Done |
| Service performance | Operations team | S1–S5 | ✅ Done |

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

### Revenue: where does the money come from, and what would a fare cap cost?

| # | Question | Technique |
|---|---|---|
| R1 | How much fare revenue does each entry zone bring in, and how much of it comes from peak journeys? | Conditional aggregation; `SUM(...) OVER ()` for % of total; `NULLIF` to avoid dividing by zero |
| R2 | How much revenue comes from incomplete journeys charged the maximum fare, and how much could passengers claim back? | Two CTEs combined with `CROSS JOIN`; comparison with the average completed fare |
| R3 | What share of journeys and revenue comes from each card type, and how many journeys are free? | `SUM(COUNT(*)) OVER ()` and `SUM(SUM(fare)) OVER ()` for shares of journeys and revenue |
| R4.a | If no passenger paid more than £6, £8 or £10 a day, how much would passengers save, and which card types would benefit most? | Daily spend per card; caps from a `VALUES` table constructor; `CROSS JOIN` scenario modelling |
| R4.b | How many travel days sit just below each cap (70–100% of the cap)? | Same scenario model, counting near-cap card-days with `BETWEEN` |

**Total fare revenue is £79,910.55 from 21,484 journeys.**

**Revenue by zone (R1):** Zone 1 brings in **44.15%** of all fare revenue (£35,278.10), and Zones 1–3 together bring in 83%. Revenue is heavily peak-driven everywhere: **78–86%** of each zone's revenue comes from peak journeys (83% overall). Zone 6 journeys cost twice as much on average (**£7.01**, against about £3.50 in Zones 1–3), so Zone 6 brings in 9.70% of revenue from 5% of journeys. Zone 5 does not appear as an entry zone.

| Entry zone | Journeys | Revenue | % of revenue | Peak % | Avg fare |
|---|---|---|---|---|---|
| 1 | 10,084 | £35,278.10 | 44.15% | 82.51% | £3.50 |
| 2 | 5,360 | £18,550.25 | 23.21% | 84.90% | £3.46 |
| 3 | 3,558 | £12,549.60 | 15.70% | 82.66% | £3.53 |
| 6 | 1,106 | £7,753.40 | 9.70% | 85.57% | £7.01 |
| 4 | 1,376 | £5,779.20 | 7.23% | 77.81% | £4.20 |

**Cost of incomplete journeys (R2):** the 594 paid incomplete journeys were each charged the £9.90 maximum fare, **£5,880.60** in total: 7.4% of all fare revenue from under 3% of journeys. Against the average completed fare of about £3.75, passengers were overcharged by about **£3,650.81**, roughly 62% of what incomplete journeys brought in. Touch-out reminders or automatic refunds would improve fairness and customer trust.

**Card types and free travel (R3):** Adult cards make **79.25%** of journeys and bring in **83.69%** of revenue; Student cards make 15.31% of journeys and bring in 16.31%. **1,169 journeys (5.44%) are free**, all on Child (371) and Freedom Pass (798) cards. Adult and Student average fares are almost identical (£3.93 vs £3.96), so the dataset applies no student discount.

**Daily fare cap (R4.a):** the data has no fare cap, so three example caps are tested. Free card types and incomplete journeys are excluded, leaving £74,029.95 of revenue in the model.

| Cap | Card type | Card-days | % capped | Total saving | Avg saving per capped day | % revenue forgone |
|---|---|---|---|---|---|---|
| £6 | Adult | 9,887 | 55.32% | £12,282.45 | £2.25 | 19.84% |
| £6 | Student | 1,853 | 59.58% | £2,492.00 | £2.26 | 20.57% |
| £8 | Adult | 9,887 | 10.63% | £5,436.55 | £5.17 | 8.78% |
| £8 | Student | 1,853 | 16.30% | £923.15 | £3.06 | 7.62% |
| £10 | Adult | 9,887 | 7.77% | £3,638.40 | £4.74 | 5.88% |
| £10 | Student | 1,853 | 5.88% | £497.20 | £4.56 | 4.10% |

A **£6 cap** would affect more than half of all travel days and forgo about **20%** of revenue, mostly on days that only just pass £6 (average saving £2.25). An **£8 cap** affects about 1 in 10 adult travel days and forgoes under 9%. At £10, 768 adult card-days are still capped with an average saving of £4.74, so a small group spends about £14.70 a day; Zone 6's high average fare (R1) is the likely reason.

To recover the revenue forgone, paid travel would need to rise by about **25%** under a £6 cap, **9%** under £8 and **6%** under £10 (forgone ÷ remaining revenue).

**Near-cap travellers (R4.b):** daily spend clusters between about **£5.60 and £8**, with 5,395 Adult and 1,041 Student card-days in that band, three to four times more than in the £6 band (£4.20–£6.00: 1,457 and 293) or the £10 band (£7.00–£10.00: 1,786 and 487). A cap inside the £6–£8 range therefore has the biggest effect on both travellers and revenue. The bands overlap, so the rows are not added together.

**Recommendation:** an **£8 daily cap** offers the best balance, protecting heavy travellers while forgoing under 9% of revenue. A £6 cap would be better **tested off-peak only**: R1 shows that just 14–22% of each zone's revenue is off-peak, so an off-peak £6 cap puts far less revenue at risk, and extra off-peak passengers cost almost nothing to carry.

**Judgement calls that changed the results:**

- **Bank holidays are off-peak.** 1 January 2026 (New Year's Day) is a bank holiday, when TfL charges off-peak fares, but the source data flagged 286 of that day's journeys as peak. `dim_date` now has an `is_bank_holiday` flag and those journeys are set to off-peak, which lowers the peak share of revenue from 84.5% to 83.0%. Fares in the source data were not changed. The data otherwise treats 1 January as a normal working day; in reality demand would be much lower.
- **Exclude incomplete journeys from the cap model.** A single £9.90 maximum fare is already above the £6 and £8 caps, so including them overstated the savings. They are analysed separately in R2.
- **Divide by the right total.** Zone shares in R1 are calculated from the zone totals (`SUM(zonal_rev) OVER ()`), so they add up to 100%.
- **Count card-days, not people.** R4 works at the level of one card on one day, because a cap applies per day; one regular commuter can appear on many days.
- **State the model's limits.** The cap model is static: it assumes people travel the same amount whatever the cap. A lower cap would encourage extra travel and recover part of the cost, which is why the break-even increase is reported. Travel days are calendar dates; TfL's real capping day runs from 04:30 to 04:29, and real caps vary by zone.

### Customers: who travels, and do they keep travelling?

| # | Question | Technique |
|---|---|---|
| C1 | How many cards behave like commuters, occasional travellers or weekend-only travellers, and how much of total travel does each group make? | `LEFT JOIN` from `dim_card` so cards with no journeys still count; `COUNT(DISTINCT CASE ...)`; rule-based segments with `CASE` |
| C2 | Of the cards that travelled on 15 or more days in January, how many still did in February and in March? | `HAVING` to keep commuter months; one row of month flags per card with `MAX(CASE ...)`; cohort counts in a summary step |
| C3 | What is the longest run of consecutive days each card travelled, and which cards travel most consistently? | Gaps and islands: date minus `ROW_NUMBER()` as a streak key; `ROW_NUMBER()` and `COUNT(*) OVER` to pick each card's best streak |
| C4 | How much fare revenue does each payment type bring in each month, and how is the mix changing? | `SUM(...) OVER (PARTITION BY month)` for the monthly mix; `LAG` for month-on-month change |

**Customer segments (C1):** all 450 cards travelled at least once. A third of the cards make three-quarters of the journeys.

| Segment | Cards | % of cards | Journeys | % of journeys | Journeys per card | % of revenue |
|---|---|---|---|---|---|---|
| Commuter | 153 | 34.00% | 16,553 | 77.05% | 108.2 | 83.88% |
| Occasional | 296 | 65.78% | 4,927 | 22.93% | 16.6 | 16.12% |
| Weekend-only | 1 | 0.22% | 4 | 0.02% | 4.0 | 0.00% |

Commuters (peak travel on 26 or more weekdays, about 2 days a week) average **108 journeys each** in the quarter against 17 for occasional travellers, and bring in **84% of revenue**. Only one card travels at weekends alone.

**Commuter retention (C2):** of **154** January commuters (15 or more travel days), **103 (66.88%)** were still commuters in February and **107 (69.48%)** in March; **102 (66.23%)** stayed all three months. About a third dropped below 15 days in February, and only **5** came back in March. Almost no new commuters appeared (1 in February, 0 in March), so the lost travel was not replaced. This confirms D5: the 13% drop in journeys after January is a **lasting change in habits**, consistent with a shift to hybrid working, not a short dip.

| | Cards | % of January commuters |
|---|---|---|
| January commuters | 154 | 100% |
| Still commuters in February | 103 | 66.88% |
| Still commuters in March | 107 | 69.48% |
| Commuters in all three months | 102 | 66.23% |
| Dropped in February, back in March | 5 | 3.25% |
| New commuters in February / March | 1 / 0 | n/a |

**Longest travel streak (C3):** the longest run of consecutive travel days is **12 days**, reached by cards 8, 363 and 450, each running Monday to Friday of two working weeks including the weekend in between. Most commuters' best streak is **6 days, Sunday to Friday**, and the most consistent cards (137, 181 and 345) reached it **5 times** each. Because streaks use calendar days, a weekday-only commuter cannot exceed 5 days, so long streaks identify people who also travel at weekends.

**Revenue by payment type (C4):** **contactless brings in 61–63% of revenue every month, Oyster 37–39%**, so the mix is stable. Contactless journeys cost more on average (about £3.95–£4.00 against £3.32–£3.40 for Oyster). From January to February contactless revenue fell 23.9% and Oyster 17.5%; allowing for February's 3 fewer days, revenue per day fell 13.1%, the same as journeys in D5. Both rose in March (+10.6% and +9.3%), but mostly because March is longer: revenue per day stayed flat.

| Month | Contactless | Oyster | Total | Contactless share |
|---|---|---|---|---|
| January | £18,969.35 | £11,198.50 | £30,167.85 | 62.88% |
| February | £14,439.55 | £9,237.95 | £23,677.50 | 60.98% |
| March | £15,972.65 | £10,092.55 | £26,065.20 | 61.28% |

**Judgement calls that changed the results:**

- **Start from all cards, not just journeys.** C1 uses `LEFT JOIN` from `dim_card` and `COUNT(journey_id)` rather than `COUNT(*)`, so a card with no journeys would show 0 rather than 1 and still be counted.
- **Order the segment rules.** A card that only travels at weekends is classed as weekend-only before the commuter test is applied, so each card falls into exactly one segment.
- **Measure retention against a fixed starting group.** C2 follows the January commuters, and counts new commuters and returners separately, so a newcomer cannot hide a loss. Retained in March (107) = all three months (102) + returned (5).
- **February is shorter.** 15 travel days is 54% of February's days but 48% of January's, a slightly higher bar; and C4's month-on-month changes compare totals, so part of February's fall is its length.
- **Include incomplete journeys in revenue.** C4 includes their maximum fares because they were charged, so its totals reconcile with R1 and R3 (£79,910.55 from 21,484 journeys). They stay excluded where a completed trip is needed (D4 routes, R4 cap model, journey times).
- **Calendar-day streaks.** C3 counts consecutive calendar days, which caps weekday-only commuters at 5 days. A working-day version would measure commuter consistency more directly and is a possible extension.

### Service performance: how reliable is each line?

| # | Question | Technique |
|---|---|---|
| S1 | What percentage of trains on each line run on time, month by month, and how do the lines rank? | Conditional aggregation; `RANK() OVER (PARTITION BY month ...)` |
| S2 | For each line, what is the on-time % on normal service compared with during disruptions? Which lines are unreliable every day, and which only when something goes wrong? | Conditional `SUM` and `AVG` in one pass; network average via `CROSS JOIN`; rule-based labels with `CASE` |
| S3 | What are the median and 90th-percentile delays on each line, at peak and off-peak? | `PERCENTILE_CONT ... WITHIN GROUP ... OVER (PARTITION BY ...)` with `SELECT DISTINCT` |
| S4 | Which disruption causes cost the most minutes in total, and on which lines? | `NOT EXISTS` to drop the contained DQ5 disruption; cause totals with `SUM() OVER` in a separate step; `DENSE_RANK` |
| S5 | When a line is disrupted, do fewer people travel on it compared with the same weekday and hour one week earlier? | Disruptions expanded to hours with a `VALUES` hours table; baseline matched with `DATEADD(day, -7, ...)`; `LEFT JOIN` + `COALESCE` for empty hours; `ROLLUP` for the total |

On time means no more than 2 minutes late (`is_late_2min = 0`). Every line runs the same timetable, 36 trains a day.

**On-time performance (S1):** the ranking is **identical in all three months**, so reliability is a lasting feature of each line, not a monthly swing. About half of District's trains are more than 2 minutes late.

| Line | January | February | March | Rank |
|---|---|---|---|---|
| Elizabeth line | 93.46% | 93.65% | 95.61% | 1 |
| Victoria | 88.71% | 91.37% | 88.53% | 2 |
| Jubilee | 83.78% | 84.03% | 81.18% | 3 |
| DLR | 79.48% | 76.19% | 77.15% | 4 |
| Northern | 68.64% | 68.15% | 67.65% | 5 |
| Central | 55.38% | 57.94% | 56.36% | 6 |
| District | 50.99% | 46.63% | 50.99% | 7 |

**Normal days vs disruptions (S2):** on normal days **District, Central and Northern are below the 75% line average**, so they are unreliable every day; the other four run well until something goes wrong. During a disruption **no train on any line runs on time** (all 306 disrupted trains are more than 2 minutes late), and every line suffers about the same: trains run **15–19 minutes later** than normal. The gap between lines therefore comes from **everyday running, not incident response**.

| Line | Normal on-time % | Normal avg delay (min) | Disrupted trains | Disrupted avg delay (min) | Extra delay (min) | Type |
|---|---|---|---|---|---|---|
| District | 51.23% | 2.88 | 101 | 19.02 | +16.14 | Unreliable every day |
| Central | 57.56% | 2.40 | 59 | 19.02 | +16.62 | Unreliable every day |
| Northern | 68.74% | 1.74 | 28 | 17.78 | +16.04 | Unreliable every day |
| DLR | 78.63% | 1.30 | 40 | 18.09 | +16.79 | Reliable except during disruptions |
| Jubilee | 83.61% | 1.09 | 25 | 16.45 | +15.36 | Reliable except during disruptions |
| Victoria | 90.34% | 0.85 | 31 | 19.40 | +18.55 | Reliable except during disruptions |
| Elizabeth line | 94.90% | 0.66 | 22 | 18.42 | +17.76 | Reliable except during disruptions |

**Typical and worst delays (S3):** **peak is worse than off-peak on every line**, in the same order as S1. District's peak median is **2.58 minutes**, so more than half its peak trains are late, and its 90th percentile is **9.56 minutes**: 1 peak train in 10 is nearly 10 minutes late.

| Line | Peak median | Peak 90th pct | Off-peak median | Off-peak 90th pct |
|---|---|---|---|---|
| District | 2.58 | 9.56 | 1.88 | 7.17 |
| Central | 2.05 | 7.59 | 1.62 | 5.50 |
| Northern | 1.49 | 5.22 | 1.12 | 3.82 |
| DLR | 1.15 | 4.20 | 0.83 | 3.00 |
| Jubilee | 0.95 | 3.29 | 0.71 | 2.48 |
| Victoria | 0.70 | 2.61 | 0.53 | 1.88 |
| Elizabeth line | 0.62 | 2.08 | 0.42 | 1.35 |

Delays in minutes; 756 peak and 2,484 off-peak trains per line.

**Disruption minutes (S4):** 74 disruptions cost **9,260 minutes**. Planned engineering works cost the most, 1,607 of them in 3 long District closures. **Signal failures are the biggest unplanned cause** (30% of the 6,735 unplanned minutes) and the only cause on all 7 lines. **By line, District loses 3,091 minutes, a third of the total, and Central 1,931**: the same two lines that are least punctual in S1.

| Cause | Disruptions | Minutes | % of minutes | Worst line (minutes) |
|---|---|---|---|---|
| Planned engineering works | 5 | 2,525 | 27.27% | District (1,607) |
| Signal failure | 23 | 2,021 | 21.83% | Central (434) |
| Train fault | 13 | 1,387 | 14.98% | Central (457) |
| Customer incident | 13 | 1,333 | 14.40% | Central (467) |
| Weather | 6 | 749 | 8.09% | District (358) |
| Track fault | 9 | 642 | 6.93% | Northern (176) |
| Staff shortage | 5 | 603 | 6.51% | District (281) |

**Effect on demand (S5):** across 160 disrupted hours, **333 journeys** were made against **339** in the same hours a week earlier, **−1.8%**. Disruptions do not measurably reduce demand: passengers still travel, they just arrive late (S2). Per-line figures swing from −57% (DLR, 3 vs 7 journeys) to +38% (Elizabeth line, 22 vs 16), but with 2–3 journeys per line per hour they are noise; only the all-lines figure is reliable.

**Recommendation:** District and Central are the priority. They are least punctual every month, unreliable on normal days, worst on typical and worst-case delays, and lose the most disruption minutes. Because disruptions add a similar 15–19 minutes on every line, the gain comes from improving their everyday running; across the network, signal failures are the unplanned cause worth investing in.

**Judgement calls that changed the results:**

- **Bank holiday is off-peak.** 1 January trains in `fact_service` were still flagged peak (84 trains); they were corrected with the `is_bank_holiday` flag, giving 756 peak and 2,484 off-peak trains per line in S3.
- **Measure disruptions by delay, not on-time %.** Every disrupted train is late, so the on-time gap only repeated the normal %. S2 compares average delay instead.
- **Judge lines against the network.** "Unreliable every day" means below the 75% line average on normal days, not a fixed target.
- **Keep early trains.** Negative delays stay in S3's percentiles; an early train is on time or better.
- **Count overlapping disruption time once.** Disruption 60 lies inside 66 (DQ5), so the District signal failure counts 54 minutes, not 77, and 74 disruptions are counted. The same rule is used in S5.
- **Compare like with like.** S5 matches each disrupted hour to the same line, weekday and hour a week earlier, and drops baselines that were disrupted, a bank holiday, or before the data starts. Whole hours are used, which dilutes the effect, so the −1.8% is a conservative estimate.

## How to run

Run the scripts in order in SQL Server Management Studio (or with `sqlcmd`):

1. `01_load_raw.sql`
2. `02_data_quality.sql`
3. `03_staging.sql`
4. `04_dw_model.sql`
5. `05_analysis.sql`: each question runs on its own, in any order

`01_load_raw.sql` is about 5.5 MB. If SSMS is slow to open it, run:

```
sqlcmd -S localhost\SQLEXPRESS -E -i 01_load_raw.sql
```

## Tools

Microsoft SQL Server (T-SQL), SQL Server Management Studio, Tableau Public.

**SQL techniques so far:** CTEs (including recursive), window functions (`LAG`, `ROW_NUMBER`, `DENSE_RANK`, `RANK`, running totals with `ROWS UNBOUNDED PRECEDING`), time bucketing with `TIMEFROMPARTS`, conditional aggregation, self-joins, anti-joins (`LEFT JOIN … IS NULL`, `NOT EXISTS`), time-range joins for overlapping intervals, `CROSS APPLY` / `OUTER APPLY`, scenario modelling with `CROSS JOIN` and `VALUES` table constructors, `NULLIF` for safe division, gaps and islands (date minus `ROW_NUMBER()`), cohort retention flags with `MAX(CASE ...)`, percentiles with `PERCENTILE_CONT`, `GROUP BY ROLLUP` for totals, schemas, primary and foreign keys, views, and row-count reconciliation.
