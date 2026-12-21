/* ------------------------------------------------------------------
   D1  Busiest stations by entries
   Question : Which 10 stations have the most entries, and what share
              of all journeys do they carry?
   Tables   : dw.fact_journey, dw.dim_station
   Notes    : incomplete journeys included (the passenger did enter).
              Window totals are calculated before TOP, so the % uses
              all 28 stations.
------------------------------------------------------------------- */
select top 10 
station_name,station_id,zone,
	count(*) as entries_per_station,
    cast(count(*)*100.0/sum(count(*))over() as decimal(5,2)) as station_entries_pct,
	cast(sum(count(*)) over (order by count(*) desc rows unbounded preceding)*100.0
				/sum(count(*))over() as decimal(5,2)) as cum_pct
from dw.fact_journey J 
join dw.dim_station S on
J.entry_station_id = S.station_id
group by station_name,station_id,zone
order by entries_per_station desc;

/* ------------------------------------------------------------------
   D2  Demand by hour: weekdays vs weekends
   Question : How does the number of journeys change through the day,
              and how does a typical weekday compare with a typical
              weekend day?
   Tables   : dw.fact_journey, dw.dim_date
   Notes    : averages per day, because the period has 64 weekdays but
              only 26 weekend days. Long layout (one row per hour per
              day type), ready for a Tableau line chart.
------------------------------------------------------------------- */

WITH day_counts AS (
    SELECT SUM(CASE WHEN is_weekend = 0 THEN 1 ELSE 0 END) AS weekdays,
           SUM(CASE WHEN is_weekend = 1 THEN 1 ELSE 0 END) AS weekend_days
    FROM dw.dim_date )
select hour_of_day,
       sum(case when is_weekend = 0 then 1 else 0 end) as weekday_journeys,
       sum(case when is_weekend = 1 then 1 else 0 end) as weekend_journeys,
       CAST(SUM(CASE WHEN d.is_weekend = 0 THEN 1 ELSE 0 END) * 1.0
            / (c.weekdays)     AS DECIMAL(6,1)) AS avg_per_weekday,
       CAST(SUM(CASE WHEN d.is_weekend = 1 THEN 1 ELSE 0 END) * 1.0
            / (c.weekend_days) AS DECIMAL(6,1)) AS avg_per_weekend_day
    from dw.fact_journey j
    join dw.dim_date d on j.date_key = d.date_key
    cross join day_counts c
group by hour_of_day,c.weekdays, c.weekend_days
order by hour_of_day asc;

/* ------------------------------------------------------------------
   D3  Busiest 15-minute window per station
   Question : For each station, which 15-minute window of the day has
              the most entries on an average weekday?
   Tables   : dw.fact_journey, dw.dim_date, dw.dim_station
   Notes    : weekdays only. DENSE_RANK keeps every slot tied for
              busiest, so a station can appear more than once.
------------------------------------------------------------------- */
--- code - 1 ---
with cte as (
select station_name,
timefromparts(
datepart(hour,entry_time),datepart(minute,entry_time)/15*15,0,0,0) as slot_start,
DATEADD(MINUTE, 15,
        TIMEFROMPARTS(DATEPART(HOUR, entry_time),
                      DATEPART(MINUTE, entry_time) / 15 * 15, 0, 0, 0)) AS slot_end,
    count(*) as entry_j
from dw.fact_journey j
join dw.dim_station s on j.entry_station_id = s.station_id
join dw.dim_date d on j.date_key = d.date_key
where d.is_weekend = 0 
group by station_name,
timefromparts(
datepart(hour,entry_time),datepart(minute,entry_time)/15*15,0,0,0),
DATEADD(MINUTE, 15,
        TIMEFROMPARTS(DATEPART(HOUR, entry_time),
                      DATEPART(MINUTE, entry_time) / 15 * 15, 0, 0, 0))),
                      st as (
select station_name,slot_start,slot_end,entry_j,
row_number() over (partition by station_name order by entry_j desc ) as r,
CAST(entry_j * 1.0
            / (SELECT COUNT(*) FROM dw.dim_date WHERE is_weekend = 0) AS DECIMAL(6,1)) AS avg_entries_per_weekday
from cte )
select * from st where r =1 
order by entry_j desc ;

---clenaer version ---

WITH cte AS (                       -- entries per station per 15-minute slot (weekdays)
    SELECT s.station_id,
           s.station_name,
           TIMEFROMPARTS(DATEPART(HOUR, j.entry_time),
                         DATEPART(MINUTE, j.entry_time) / 15 * 15, 0, 0, 0) AS slot_start,
           COUNT(*) AS entries
    FROM dw.fact_journey j
    JOIN dw.dim_station s ON j.entry_station_id = s.station_id
    JOIN dw.dim_date    d ON j.date_key = d.date_key
    WHERE d.is_weekend = 0
    GROUP BY s.station_id,
             s.station_name,
             TIMEFROMPARTS(DATEPART(HOUR, j.entry_time),
                           DATEPART(MINUTE, j.entry_time) / 15 * 15, 0, 0, 0)
),
st AS (                             -- rank the slots within each station
    SELECT station_id, station_name, slot_start, entries,
           DENSE_RANK() OVER (PARTITION BY station_id ORDER BY entries DESC) AS rnk
    FROM cte
)
SELECT station_name,
       slot_start,
       DATEADD(MINUTE, 15, slot_start) AS slot_end,
       entries,
       CAST(entries * 1.0
            / (SELECT COUNT(*) FROM dw.dim_date WHERE is_weekend = 0) AS DECIMAL(6,1)) AS avg_entries_per_weekday
FROM st
WHERE rnk = 1
ORDER BY avg_entries_per_weekday DESC, station_name;

--- code - 2 --- (tied journey slots) 
WITH cte AS (
    SELECT s.station_id,
           s.station_name,
           TIMEFROMPARTS(DATEPART(HOUR, j.entry_time),
                         DATEPART(MINUTE, j.entry_time) / 15 * 15, 0, 0, 0) AS slot_start,
           COUNT(*) AS entries
    FROM dw.fact_journey j
    JOIN dw.dim_station s ON j.entry_station_id = s.station_id
    JOIN dw.dim_date    d ON j.date_key = d.date_key
    WHERE d.is_weekend = 0
    GROUP BY s.station_id,
             s.station_name,
             TIMEFROMPARTS(DATEPART(HOUR, j.entry_time),
                           DATEPART(MINUTE, j.entry_time) / 15 * 15, 0, 0, 0)
),
st AS (
    SELECT station_id, station_name, slot_start, entries,
           DENSE_RANK() OVER (PARTITION BY station_id ORDER BY entries DESC) AS rnk
    FROM cte
)
SELECT station_name,
       COUNT(*)        AS tied_slots,
       MIN(slot_start) AS first_tied_slot,
       MAX(slot_start) AS last_tied_slot
FROM st
WHERE rnk = 1
GROUP BY station_id, station_name
HAVING COUNT(*) > 1;

/* Finding: the most crowded moment is Stratford at 08:00-08:15, with
   about 2.1 entries per weekday, followed by Brixton at 07:45-08:00 (2.0).
   18 of 28 stations are busiest in the morning (07:30-08:15), most often
   at 08:00-08:15 (10 stations); 11 are busiest in the evening
   (17:45-18:30). Shepherd's Bush has two equally busy windows (07:45 and
   17:45). Counts are small because the dataset is a 450-card sample; the
   timing pattern is the finding. */



/* ------------------------------------------------------------------
   D4  Top journeys in the morning peak
   Question : Which 20 origin-destination pairs are travelled most in
              the weekday morning peak (06:30-09:30)?
   Tables   : dw.fact_journey, dw.dim_station (twice: entry and exit)
   Notes    : is_peak = 1 already means a weekday; hour < 12 keeps the
              morning peak only. Incomplete journeys are excluded (no
              destination). A->B and B->A are counted as separate
              routes, because commuters travel in one direction each
              morning.
------------------------------------------------------------------- */

select top 20  s1.station_name as entry_station_name,s2.station_name as exit_station_name,
s1.zone as ent_zone,s2.zone as ext_zone,
cast(avg(j.fare) as decimal(5,2)) as avg_fare,
count(*) as entries 
from dw.fact_journey j
join dw.dim_station s1 on j.entry_station_id = s1.station_id
join dw.dim_station s2 on j.exit_station_id = s2.station_id 
join dw.dim_date d on j.date_key = d.date_key 
where 
cast(entry_time as TIME(0)) >='06:30' AND
CAST(entry_time AS TIME(0)) < '09:30' AND 
d.is_weekend = 0
group by s1.station_name,s1.zone,
         s2.station_name,s2.zone
order by entries desc;


/* ------------------------------------------------------------------
   D5  Journeys by line, month on month
   Question : Which line carries the most journeys, and how did each
              line's volume change from January to February to March?
   Tables   : dw.fact_journey, dw.dim_line, dw.dim_date
   Notes    : months have 31, 28 and 31 days, so the change is measured
              on journeys per day, not monthly totals.
------------------------------------------------------------------- */

with cte as (
select line_name,
       count(*) as journeys,
       month_no,
       month_name,
       count(distinct day_of_month) as no_of_days,
       cast(count(*)*1.0/count(distinct day_of_month) as decimal(4,0)) as avg_journeys
       from dw.fact_journey j
       join dw.dim_date d on j.date_key = d.date_key
       join dw.dim_line l on j.line_id = l.line_id
group by month_no,line_name,month_name)
select line_name,
       journeys,
       month_name,
       no_of_days,
       ((avg_journeys - lag(avg_journeys) over(partition by line_name order by month_no asc))
       / lag(avg_journeys) over(partition by line_name order by month_no asc)) as growth_pct
from cte 
order by line_name,month_no asc;

--- cleaner version ---

WITH line_month AS (                 -- journeys per line per month
    SELECT l.line_id, l.line_name, d.month_no, d.month_name,
           COUNT(*) AS journeys
    FROM dw.fact_journey j
    JOIN dw.dim_date d ON j.date_key = d.date_key
    JOIN dw.dim_line l ON j.line_id  = l.line_id
    GROUP BY l.line_id, l.line_name, d.month_no, d.month_name
),
month_days AS (                      -- days in each month, from the calendar
    SELECT month_no, COUNT(*) AS no_of_days
    FROM dw.dim_date
    GROUP BY month_no
),
per_day AS (
    SELECT lm.*, md.no_of_days,
           lm.journeys * 1.0 / md.no_of_days AS avg_journeys
    FROM line_month lm
    JOIN month_days md ON lm.month_no = md.month_no
)
SELECT line_name,
       month_name,
       journeys,
       no_of_days,
       CAST(avg_journeys AS DECIMAL(8,1)) AS avg_journeys_per_day,
       CAST((avg_journeys - LAG(avg_journeys) OVER (PARTITION BY line_id ORDER BY month_no)) * 100.0
            / LAG(avg_journeys) OVER (PARTITION BY line_id ORDER BY month_no)
            AS DECIMAL(6,2)) AS pct_change_vs_prev_month
FROM per_day
ORDER BY line_name, month_no;

/* ==================================================================
   REVENUE (asked by the Finance team)
   ================================================================== */

/* ------------------------------------------------------------------
   R1  Revenue by entry zone
   Question : How much fare revenue does each entry zone bring in, and
              how much of it comes from peak journeys?
   Tables   : dw.fact_journey, dw.dim_station
   Notes    : zone shares are calculated from the zone totals
              (SUM(...) OVER ()), so they add up to 100%. NULLIF avoids
              dividing by zero.
------------------------------------------------------------------- */
with zone_details as (
    select s.zone as st_zone,
           count(*) as journeys,
           sum(j.fare) as zonal_rev,
           sum(case when j.is_peak = 1 then j.fare else 0 end) as peak_rev
    from dw.fact_journey j
    join dw.dim_station s on j.entry_station_id = s.station_id
    group by s.zone
)
select st_zone,
       journeys,
       zonal_rev,
       cast(zonal_rev * 100.0 / sum(zonal_rev) over () as decimal(5,2)) as zonal_pct,
       peak_rev,
       cast(peak_rev * 100.0 / nullif(zonal_rev, 0) as decimal(5,2)) as peak_pct,
       cast(zonal_rev / nullif(journeys, 0) as decimal(6,2)) as avg_fare
from zone_details
order by zonal_rev desc;

/* Finding: Zone 1 brings in 44.15% of fare revenue (£35,278.10) and
   Zones 1-3 together 83%. 78-86% of each zone's revenue is from peak
   journeys (83% overall; 1 Jan bank holiday treated as off-peak). Zone 6 fares average £7.01, twice Zones 1-3 (about £3.50),
   so Zone 6 brings in 9.70% of revenue from 5% of journeys. */


/* ------------------------------------------------------------------
   R2  Cost of incomplete journeys
   Question : How much revenue comes from incomplete journeys charged
              the maximum fare, and how much could passengers claim back?
   Tables   : dw.fact_journey
   Notes    : ASSUMPTION. A passenger could claim back the difference
              between the charge and the average fare of a completed,
              paid journey. Free card types are charged £0, so only paid
              incomplete journeys are compared.
------------------------------------------------------------------- */
with incomplete_journey_details as (
    select count(*) as incomplete_journeys,
           sum(fare) as rev_incomplete_journey,
           sum(case when fare > 0 then 1 else 0 end) as incomplete_payments
    from dw.fact_journey
    where entry_station_id is not null
      and exit_station_id is null
),
avg_fare_completed_journeys as (
    select avg(fare) as avg_fare
    from dw.fact_journey
    where exit_station_id is not null
      and fare > 0
)
select incomplete_journeys,
       rev_incomplete_journey,
       incomplete_payments,
       cast(rev_incomplete_journey - (incomplete_payments * avg_fare) as decimal(12,2)) as claimable_amount
from incomplete_journey_details
cross join avg_fare_completed_journeys;

/* Finding: 594 paid incomplete journeys were charged the £9.90 maximum
   fare, £5,880.60 in total (7.4% of fare revenue from under 3% of
   journeys). Against the average completed fare of about £3.75,
   passengers were overcharged by about £3,650.81. */


/* ------------------------------------------------------------------
   R3  Card types and free travel
   Question : What share of journeys and of revenue comes from each card
              type, and how many journeys are free?
   Tables   : dw.fact_journey, dw.dim_card
   Notes    : average fares include incomplete-journey maximum fares.
------------------------------------------------------------------- */
select c.card_type,
       count(*)                                                              as journeys,
       sum(case when j.fare > 0 then 1 else 0 end)                           as paid_journeys,
       sum(case when j.fare = 0 then 1 else 0 end)                           as free_journeys,
       cast(count(*) * 100.0 / sum(count(*)) over () as decimal(5,2))        as pct_of_journeys,
       cast(sum(j.fare) as decimal(12,2))                                    as revenue,
       cast(sum(j.fare) * 100.0 / sum(sum(j.fare)) over () as decimal(5,2))  as pct_of_revenue,
       cast(avg(j.fare) as decimal(6,2))                                     as avg_fare
from dw.fact_journey j
join dw.dim_card c on j.card_id = c.card_id
group by c.card_type
order by revenue desc;

/* Finding: Adult cards make 79.25% of journeys and bring in 83.69% of
   revenue; Student cards 15.31% and 16.31%. 1,169 journeys (5.44%) are
   free (Child 371, Freedom Pass 798). Adult and Student average fares
   are almost identical (£3.93 vs £3.96): the data has no student discount. */


/* ------------------------------------------------------------------
   R4.a  Daily fare cap scenarios
   Question : If no passenger paid more than a fixed amount per day
              (£6, £8 or £10), how much would passengers save, and which
              card types would benefit most?
   Tables   : dw.fact_journey, dw.dim_card
   Notes    : ASSUMPTION. The data has no fare cap, so three example caps
              are tested. Free card types (Freedom Pass, Child) are
              excluded. Incomplete journeys are excluded, because a single
              £9.90 maximum fare is already above the £6 and £8 caps and
              would overstate the savings. Travel day = calendar date.
              The model is static: it assumes travel does not change
              with the cap.
------------------------------------------------------------------- */
with daily_journey_details as (
    select j.card_id,
           c.card_type,
           cast(j.entry_time as date) as travel_date,
           sum(j.fare) as daily_spend
    from dw.fact_journey j
    join dw.dim_card c on j.card_id = c.card_id
    where c.card_type not in ('Freedom Pass', 'Child')
      and j.exit_station_id is not null
    group by j.card_id, c.card_type, cast(j.entry_time as date)
),
daily_caps as (
    select cap from (values (6.00), (8.00), (10.00)) v(cap)
),
savings as (
    select d.card_id, d.travel_date, d.daily_spend, d.card_type, dc.cap,
           case when d.daily_spend > dc.cap then d.daily_spend - dc.cap else 0 end as saving
    from daily_journey_details d
    cross join daily_caps dc
)
select cap,
       card_type,
       count(*) as card_days,
       sum(case when saving > 0 then 1 else 0 end) as card_days_capped,
       cast(sum(case when saving > 0 then 1 else 0 end) * 100.0 / nullif(count(*), 0) as decimal(6,2)) as capped_pct,
       cast(sum(saving) as decimal(12,2)) as total_saving,
       cast(sum(saving) / nullif(sum(case when saving > 0 then 1 else 0 end), 0) as decimal(6,2)) as avg_capped_saving,
       cast(sum(saving) * 100.0 / nullif(sum(daily_spend), 0) as decimal(6,2)) as rev_lost_pct
from savings
group by cap, card_type
order by cap, card_type;

/* Finding: a £6 cap would cap 55% of Adult and 60% of Student card-days
   and forgo about 20% of revenue (average saving only £2.25). An £8 cap
   caps about 1 in 10 Adult days and forgoes under 9%. Break-even needs
   about +25% paid travel at £6, +9% at £8, +6% at £10. */


/* ------------------------------------------------------------------
   R4.b  Near-cap travellers
   Question : How many travel days sit just below each cap (70-100% of
              the cap)? These are the travellers most likely to travel
              more if the cap were lowered.
   Tables   : dw.fact_journey, dw.dim_card
   Notes    : same exclusions as R4.a. Counts card-days, not people. The
              bands overlap, so rows should not be added together.
------------------------------------------------------------------- */
with daily_journey_details as (
    select j.card_id,
           c.card_type,
           cast(j.entry_time as date) as travel_date,
           sum(j.fare) as daily_spend
    from dw.fact_journey j
    join dw.dim_card c on j.card_id = c.card_id
    where c.card_type not in ('Freedom Pass', 'Child')
      and j.exit_station_id is not null
    group by j.card_id, c.card_type, cast(j.entry_time as date)
),
daily_caps as (
    select cap from (values (6.00), (8.00), (10.00)) v(cap)
)
select dc.cap,
       d.card_type,
       sum(case when d.daily_spend between dc.cap * 0.7 and dc.cap then 1 else 0 end) as near_cap_days
from daily_journey_details d
cross join daily_caps dc
group by dc.cap, d.card_type
order by d.card_type, dc.cap;

/* Finding: daily spend clusters between about £5.60 and £8 (5,395 Adult
   and 1,041 Student card-days), three to four times more than the other
   bands. Recommendation: an £8 cap balances customer benefit and
   revenue; test a £6 cap off-peak only, where 14-22% of revenue sits. */

/* ==================================================================
   CUSTOMERS (asked by the Customer and marketing team)
   ================================================================== */

/* ------------------------------------------------------------------
   C1  Customer segments
   Question : How many cards behave like commuters, occasional
              travellers or weekend-only travellers, and how much of
              total travel does each group make?
   Tables   : dw.dim_card, dw.fact_journey, dw.dim_date
   Notes    : ASSUMPTION. Segments are assigned in this order:
              No travel    = card with no journeys in the period
              Weekend-only = every travel day is a weekend day
              Commuter     = travels in the peak on 26 or more weekdays
                             (about 2 days a week over 13 weeks)
              Occasional   = everyone else who travelled
              The weekday condition is applied explicitly rather than
              relying on how is_peak was built. Cards with no journeys
              are kept so all 450 cards are counted. Free card types
              are included, with £0 revenue.
------------------------------------------------------------------- */
with card_activity as (                 -- one row per card
    select c.card_id,
           count(j.journey_id)                                                            as journeys,
           count(distinct j.date_key)                                                     as travel_days,
           count(distinct case when j.is_peak = 1 and d.is_weekend = 0 then j.date_key end) as peak_weekday_days,
           count(distinct case when d.is_weekend = 1 then j.date_key end)                 as weekend_days,
           sum(isnull(j.fare, 0))                                                         as revenue
    from dw.dim_card c
    left join dw.fact_journey j on c.card_id = j.card_id
    left join dw.dim_date d     on j.date_key = d.date_key
    group by c.card_id
),
segments as (                           -- assign each card to one segment
    select *,
           case when travel_days = 0            then 'No travel'
                when weekend_days = travel_days then 'Weekend-only'
                when peak_weekday_days >= 26    then 'Commuter'
                else 'Occasional'
           end as segment
    from card_activity
)
select segment,
       count(*)                                                                            as cards,
       cast(count(*) * 100.0 / sum(count(*)) over () as decimal(5,2))                      as pct_of_cards,
       sum(journeys)                                                                       as journeys,
       cast(sum(journeys) * 100.0 / nullif(sum(sum(journeys)) over (), 0) as decimal(5,2)) as pct_of_journeys,
       cast(sum(journeys) * 1.0 / nullif(count(*), 0) as decimal(6,1))                     as avg_journeys_per_card,
       cast(sum(revenue) * 100.0 / nullif(sum(sum(revenue)) over (), 0) as decimal(5,2))   as pct_of_revenue
from segments
group by segment
order by journeys desc;

/* Finding: all 450 cards travelled at least once. 153 commuters (34% of
   cards) make 77.05% of journeys and bring in 83.88% of revenue, averaging
   108 journeys each in the quarter. 296 occasional travellers (66% of
   cards) make 22.93% of journeys (17 each). Only 1 card is weekend-only
   (4 journeys). A third of the customers drive three-quarters of travel. */


/* ------------------------------------------------------------------
   C2  Commuter retention
   Question : Of the cards that travelled on 15 or more days in January,
              how many still travelled on 15 or more days in February
              and in March?
   Tables   : dw.fact_journey
   Notes    : ASSUMPTION. Commuter in a month = travelled on 15 or more
              days that month (February has 28 days, so 15 days is a
              slightly higher bar). New = commuter for the first time
              that month. Returned = January commuter who dropped off in
              February and came back in March. Data covers 2026 only, so
              month(entry_time) identifies each month.
              Check: retained_mar = retained_all_three + returned_in_mar.
------------------------------------------------------------------- */
with commuter_months as (               -- months in which a card travelled on 15+ days
    select card_id,
           month(entry_time) as month_no
    from dw.fact_journey
    group by card_id, month(entry_time)
    having count(distinct date_key) >= 15
),
card_flags as (                         -- one row per card: commuter in each month? (1 = yes)
    select card_id,
           max(case when month_no = 1 then 1 else 0 end) as jan,
           max(case when month_no = 2 then 1 else 0 end) as feb,
           max(case when month_no = 3 then 1 else 0 end) as mar
    from commuter_months
    group by card_id
),
summary as (                            -- count each group once
    select sum(jan)                                                          as jan_commuters,
           sum(case when jan = 1 and feb = 1             then 1 else 0 end) as retained_feb,
           sum(case when jan = 1 and mar = 1             then 1 else 0 end) as retained_mar,
           sum(case when jan = 1 and feb = 1 and mar = 1 then 1 else 0 end) as retained_all_three,
           sum(case when jan = 1 and feb = 0 and mar = 1 then 1 else 0 end) as returned_in_mar,
           sum(case when jan = 0 and feb = 1             then 1 else 0 end) as new_in_feb,
           sum(case when jan = 0 and feb = 0 and mar = 1 then 1 else 0 end) as new_in_mar
    from card_flags
)
select jan_commuters,
       retained_feb,
       retained_mar,
       retained_all_three,
       returned_in_mar,
       new_in_feb,
       new_in_mar,
       cast(retained_feb       * 100.0 / nullif(jan_commuters, 0) as decimal(5,2)) as ret_feb_pct,
       cast(retained_mar       * 100.0 / nullif(jan_commuters, 0) as decimal(5,2)) as ret_mar_pct,
       cast(retained_all_three * 100.0 / nullif(jan_commuters, 0) as decimal(5,2)) as ret_all_three_pct
from summary;

/* Finding: of 154 January commuters, 103 (66.88%) were still commuters
   in February and 107 (69.48%) in March; 102 (66.23%) stayed all three
   months. About a third dropped below 15 travel days in February and only
   5 came back in March, while almost no new commuters appeared (1 in
   February, 0 in March). The fall is a lasting change in habits, not a
   short dip, which supports the hybrid-working explanation for D5's 13%
   drop in journeys. Check: 107 = 102 + 5. */

--- First version: same results, with each count written out again for
--- every percentage. Refactored above to count each group once in a
--- summary step.
with card_details as (
    select card_id,
           month(entry_time) as months,
           count(distinct date_key) as travel_days
    from dw.fact_journey
    group by card_id, month(entry_time)
    having count(distinct date_key) >= 15
),
cte as (
    select card_id,
           max(case when months = 1 then 1 else 0 end) as Jan,
           max(case when months = 2 then 1 else 0 end) as Feb,
           max(case when months = 3 then 1 else 0 end) as Mar
    from card_details
    group by card_id
)
select sum(Jan) as jan_commuters,
       sum(case when Jan = 0 and Feb = 1 then 1 else 0 end)             as new_in_feb,
       sum(case when Jan = 1 and Feb = 1 then 1 else 0 end)             as retained_Feb,
       sum(case when Jan = 0 and Feb = 0 and Mar = 1 then 1 else 0 end) as new_in_mar,
       sum(case when Jan = 1 and Mar = 1 then 1 else 0 end)             as retained_Mar,
       sum(case when Jan = 1 and Feb = 0 and Mar = 1 then 1 else 0 end) as returned_in_mar,
       sum(case when Jan = 1 and Feb = 1 and Mar = 1 then 1 else 0 end) as retained_all_three,
       cast(sum(case when Jan = 1 and Feb = 1 then 1 else 0 end) * 100.0
            / nullif(sum(Jan), 0) as decimal(5,2))                      as ret_JF_pct,
       cast(sum(case when Jan = 1 and Mar = 1 then 1 else 0 end) * 100.0
            / nullif(sum(Jan), 0) as decimal(5,2))                      as ret_JM_pct,
       cast(sum(case when Jan = 1 and Feb = 1 and Mar = 1 then 1 else 0 end) * 100.0
            / nullif(sum(Jan), 0) as decimal(5,2))                      as ret_JFM_pct
from cte;


/* ------------------------------------------------------------------
   C3  Longest travel streak
   Question : What is the longest run of consecutive days each card
              travelled, and which cards travel most consistently?
   Tables   : dw.fact_journey
   Notes    : gaps-and-islands using date - ROW_NUMBER(): within a run of
              consecutive days the date and the row number both rise by
              one, so their difference is constant and identifies the
              streak. Several journeys on one day count as one travel day.
              Calendar days are used, so a weekend without travel ends a
              streak; a weekday-only commuter's streak is capped at about
              5 days. times_achieved = how many streaks of that length the
              card had; ties show the latest one.
------------------------------------------------------------------- */
with travel_days as (                   -- one row per card per travel day
    select card_id,
           cast(entry_time as date) as travel_date
    from dw.fact_journey
    group by card_id, cast(entry_time as date)
),
streaks as (                            -- every streak: consecutive days share a streak_key
    select card_id,
           min(travel_date) as streak_start,
           max(travel_date) as streak_end,
           count(*)         as streak_days
    from (
        select card_id,
               travel_date,
               dateadd(day, -row_number() over (partition by card_id order by travel_date),
                       travel_date) as streak_key
        from travel_days
    ) a
    group by card_id, streak_key
),
best as (                               -- each card's longest streak
    select *,
           count(*)     over (partition by card_id, streak_days)                              as times_achieved,
           row_number() over (partition by card_id order by streak_days desc, streak_end desc) as rn
    from streaks
)
select card_id,
       streak_days  as longest_streak_days,
       times_achieved,
       streak_start as latest_streak_start,
       streak_end   as latest_streak_end
from best
where rn = 1
order by longest_streak_days desc, times_achieved desc, card_id;

/* Finding: the longest streak is 12 days (cards 8, 363 and 450): each
   ran Monday to Friday of two working weeks, including the weekend in
   between. Most commuters' best streak is 6 days, Sunday to Friday, and
   the most consistent cards (137, 181 and 345) reached that 6-day streak
   5 times. Streaks of 9 days for cards 352 and 369 start on 1 January, a
   bank holiday. Because calendar days are used, weekday-only commuters
   cannot exceed 5 days, so long streaks mark people who also travel at
   weekends. */


/* ------------------------------------------------------------------
   C4  Revenue by payment type and month
   Question : How much fare revenue does each payment type bring in each
              month, and how is the mix changing?
   Tables   : dw.fact_journey, dw.dim_card, dw.dim_date
   Notes    : incomplete journeys are included, because their maximum
              fares were charged, so totals match R1 and R3. Free card
              types appear with £0. Month-on-month change compares
              monthly totals; February has 3 fewer days than January and
              March, which accounts for part of its fall. January's
              change is NULL (no previous month).
------------------------------------------------------------------- */
with monthly as (                       -- journeys and revenue per payment type per month
    select c.payment_type,
           d.month_no,
           d.month_name,
           count(*)    as journeys,
           sum(j.fare) as revenue
    from dw.fact_journey j
    join dw.dim_card c on j.card_id  = c.card_id
    join dw.dim_date d on j.date_key = d.date_key
    group by c.payment_type, d.month_no, d.month_name
)
select month_name,
       payment_type,
       journeys,
       cast(revenue as decimal(12,2))                                     as revenue,
       cast(sum(revenue) over (partition by month_no) as decimal(12,2))   as monthly_rev,
       cast(revenue * 100.0 / nullif(sum(revenue) over (partition by month_no), 0)
            as decimal(5,2))                                              as pct_of_month_revenue,
       cast((revenue - lag(revenue) over (partition by payment_type order by month_no)) * 100.0
            / nullif(lag(revenue) over (partition by payment_type order by month_no), 0)
            as decimal(6,2))                                              as pct_change_vs_prev_month
from monthly
order by month_no, revenue desc;

/* Finding: Contactless brings in 61-63% of revenue every month and
   Oyster 37-39%, so the payment mix is stable. Contactless journeys
   cost more on average (about £3.95-£4.00 vs £3.32-£3.40). From January
   to February contactless revenue fell 23.9% and Oyster 17.5% (13.1%
   per day overall once February's shorter length is allowed for). Both
   rose in March (+10.6% and +9.3%), but mostly because March is 3 days
   longer: revenue per day stayed flat, matching the D5 pattern.
   Totals reconcile: £79,910.55 from 21,484 journeys. */