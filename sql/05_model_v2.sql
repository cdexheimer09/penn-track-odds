-- Model v2: start from where trains actually board, and treat a train's own history as a nudge.
--
--   station rate   how often each track is used by NJ Transit trains overall (recent weeks, recency-weighted,
--                  including tracks already posted earlier the same day)
--   -> line rate   that line's own track mix, shrunk toward the station rate (line_k = how many trips of
--                  evidence the station rate counts for)
--   -> time rate   the line's mix in this time-of-day bucket (AM peak / PM peak / off-peak), shrunk toward the line
--   -> train       the train number's own history, weighted alpha = n / (n + own_k), so a couple of trips barely
--                  move the odds and a consistent long record takes over
--   x blocking     tracks held by trains leaving near our time are pushed down
--
-- The original model stays available as penn.score_cases_v1; penn.score_cases picks by params->>'model'.

-- The original model, kept under its own name.
create or replace function penn.score_cases_v1(p_cases jsonb, p_params jsonb)
returns table (case_id text, track text, probability numeric, history_n int, occupied_by text)
language sql stable as $$
with prm as (
  select coalesce((p_params->>'own_decay')::numeric, 45)        as own_decay,
         coalesce((p_params->>'own_window')::numeric::int, 120)          as own_window,
         coalesce((p_params->>'daytype_mismatch')::numeric, .35) as daytype_mismatch,
         coalesce((p_params->>'sim_weight')::numeric, .3)       as sim_weight,
         coalesce((p_params->>'sim_decay')::numeric, 30)        as sim_decay,
         coalesce((p_params->>'sim_window')::numeric::int, 60)           as sim_window,
         coalesce((p_params->>'sim_minutes')::numeric, 45)      as sim_minutes,
         coalesce((p_params->>'prior')::numeric, .05)           as prior,
         coalesce((p_params->>'block_near')::numeric, .03)      as block_near,
         coalesce((p_params->>'block_far')::numeric, .5)        as block_far,
         coalesce((p_params->>'near_window')::numeric, 10)      as near_window
),
c as (
  select x.case_id, x.train_id, x.line_code, x.destination, x.sched_dep,
         coalesce(x.eff_dep, x.sched_dep) as eff_dep, x.asof,
         coalesce(x.blockers, '{}'::jsonb) as blockers,
         (x.asof at time zone 'America/New_York')::date as asof_date,
         extract(isodow from x.sched_dep at time zone 'America/New_York') in (6,7) as weekend,
         extract(hour from x.sched_dep at time zone 'America/New_York') * 60
           + extract(minute from x.sched_dep at time zone 'America/New_York') as tod
  from jsonb_to_recordset(p_cases) as x(case_id text, train_id text, line_code text, destination text,
                                        sched_dep timestamptz, eff_dep timestamptz, asof timestamptz, blockers jsonb)
),
own as (   -- where this train number boarded on earlier days
  select c.case_id, d.track,
         sum(exp(-(c.asof_date - d.service_date)::numeric / prm.own_decay)
             * case when (extract(isodow from d.service_date) in (6,7)) = c.weekend then 1 else prm.daytype_mismatch end) as w,
         count(*)::int as n
  from c cross join prm
  join penn.departures d on d.train_id = c.train_id and d.track is not null
   and d.service_date < c.asof_date and d.service_date >= c.asof_date - prm.own_window
  group by 1, 2
),
sim as (   -- where similar trains (same line + destination, similar time of day) boarded
  select c.case_id, d.track,
         sum(prm.sim_weight * exp(-(c.asof_date - d.service_date)::numeric / prm.sim_decay)) as w
  from c cross join prm
  join penn.departures d on d.line_code = c.line_code and d.destination = c.destination
   and d.train_id <> c.train_id and d.track is not null and not d.is_amtrak
   and d.service_date < c.asof_date and d.service_date >= c.asof_date - prm.sim_window
   and abs(extract(hour from d.sched_dep at time zone 'America/New_York') * 60
           + extract(minute from d.sched_dep at time zone 'America/New_York') - c.tod) <= prm.sim_minutes
  group by 1, 2
),
has as (select o.case_id from own o union select s.case_id from sim s),
tracks_by_day as (
  select d.service_date, d.track, min(d.track_posted_at) as first_posted
  from penn.departures d
  where d.track is not null and not d.is_amtrak
    and d.service_date >= (select min(asof_date) from c) - 60
  group by 1, 2
),
universe as (   -- every NJT track in recent use is a candidate, plus any from this train's history
  select c.case_id, t.track
  from c join has h on h.case_id = c.case_id
  join tracks_by_day t on t.service_date between c.asof_date - 60 and c.asof_date
   and (t.service_date < c.asof_date or t.first_posted < c.asof)
  union select o.case_id, o.track from own o
  union select s.case_id, s.track from sim s
),
blk as (
  select c.case_id, b.key as track, (b.value->>'gap')::numeric as gap, b.value->>'who' as who
  from c cross join lateral jsonb_each(c.blockers) b
),
scored as (
  select u.case_id, u.track,
         (coalesce(o.w, 0) + coalesce(s.w, 0) + prm.prior)
           * case when bl.gap is null then 1
                  when bl.gap >= -prm.near_window then prm.block_near   -- held by a train leaving near our time
                  else prm.block_far end as score,                       -- held by one leaving well before us
         coalesce(o.n, 0) as n, bl.who
  from universe u cross join prm
  left join own o on o.case_id = u.case_id and o.track = u.track
  left join sim s on s.case_id = u.case_id and s.track = u.track
  left join blk bl on bl.case_id = u.case_id and bl.track = u.track
)
select sc.case_id, sc.track, round(sc.score / nullif(sum(sc.score) over (partition by sc.case_id), 0), 4), sc.n, sc.who
from scored sc;
$$;

create or replace function penn.tod_bucket(ts timestamptz)
returns text language sql immutable as $$
  select case
    when extract(isodow from ts at time zone 'America/New_York') in (6, 7) then 'weekend'
    when extract(hour from ts at time zone 'America/New_York') between 6 and 9 then 'am_peak'
    when extract(hour from ts at time zone 'America/New_York') between 16 and 19 then 'pm_peak'
    else 'off_peak' end
$$;

create or replace function penn.score_cases_v2(p_cases jsonb, p_params jsonb)
returns table (case_id text, track text, probability numeric, history_n int, occupied_by text)
language sql stable as $$
with prm as (
  select coalesce((p_params->>'base_window')::numeric::int, 28)  as base_window,
         coalesce((p_params->>'base_decay')::numeric, 21)       as base_decay,
         coalesce((p_params->>'smooth')::numeric, 0.5)          as smooth,
         coalesce((p_params->>'line_k')::numeric, 20)           as line_k,
         coalesce((p_params->>'tod_k')::numeric, 15)            as tod_k,
         coalesce((p_params->>'own_k')::numeric, 8)             as own_k,
         coalesce((p_params->>'own_decay')::numeric, 45)        as own_decay,
         coalesce((p_params->>'own_window')::numeric::int, 120) as own_window,
         coalesce((p_params->>'daytype_mismatch')::numeric, .35) as daytype_mismatch,
         coalesce((p_params->>'block_near')::numeric, .03)      as block_near,
         coalesce((p_params->>'block_far')::numeric, .5)        as block_far,
         coalesce((p_params->>'near_window')::numeric, 10)      as near_window
),
c as (
  select x.case_id, x.train_id, x.line_code, x.sched_dep, x.asof,
         coalesce(x.blockers, '{}'::jsonb) as blockers,
         (x.asof at time zone 'America/New_York')::date as asof_date,
         extract(isodow from x.sched_dep at time zone 'America/New_York') in (6, 7) as weekend,
         penn.tod_bucket(x.sched_dep) as tod
  from jsonb_to_recordset(p_cases) as x(case_id text, train_id text, line_code text, destination text,
                                        sched_dep timestamptz, eff_dep timestamptz, asof timestamptz, blockers jsonb)
),
-- Recent NJT boardings visible at each case's moment (earlier days, or posted earlier today).
recent as (
  select d.service_date, d.track, d.line_code, penn.tod_bucket(d.sched_dep) as tod, d.track_posted_at
  from penn.departures d
  where not d.is_amtrak and d.track is not null
    and d.service_date >= (select min(asof_date) from c) - (select base_window from prm)
),
hist as (
  select c.case_id, r.track,
         exp(-(c.asof_date - r.service_date)::numeric / prm.base_decay) as w,
         (r.line_code = c.line_code) as same_line,
         (r.line_code = c.line_code and r.tod = c.tod) as same_line_tod
  from c cross join prm
  join recent r on r.service_date >= c.asof_date - prm.base_window
   and (r.service_date < c.asof_date or r.track_posted_at < c.asof)
),
own as (
  select c.case_id, d.track,
         sum(exp(-(c.asof_date - d.service_date)::numeric / prm.own_decay)
             * case when (extract(isodow from d.service_date) in (6, 7)) = c.weekend then 1 else prm.daytype_mismatch end) as w,
         count(*)::int as n
  from c cross join prm
  join penn.departures d on d.train_id = c.train_id and d.track is not null and not d.is_amtrak
   and d.service_date < c.asof_date and d.service_date >= c.asof_date - prm.own_window
  group by 1, 2
),
agg as (
  select case_id, track,
         sum(w) as w_st,
         coalesce(sum(w) filter (where same_line), 0) as w_ln,
         coalesce(sum(w) filter (where same_line_tod), 0) as w_lt
  from hist group by 1, 2
),
universe as (
  select a.case_id, a.track from agg a
  union select o.case_id, o.track from own o
),
j as (
  select u.case_id, u.track,
         coalesce(a.w_st, 0) as w_st, coalesce(a.w_ln, 0) as w_ln, coalesce(a.w_lt, 0) as w_lt,
         coalesce(o.w, 0) as w_own, coalesce(o.n, 0) as n_own,
         count(*) over (partition by u.case_id) as nu
  from universe u
  left join agg a on a.case_id = u.case_id and a.track = u.track
  left join own o on o.case_id = u.case_id and o.track = u.track
),
tot as (
  select j.*,
         sum(w_st)  over (partition by case_id) as t_st,
         sum(w_ln)  over (partition by case_id) as t_ln,
         sum(w_lt)  over (partition by case_id) as t_lt,
         sum(w_own) over (partition by case_id) as t_own
  from j
),
p_station as (
  select t.*, (t.w_st + prm.smooth) / (t.t_st + prm.smooth * t.nu) as p_st from tot t cross join prm
),
p_line as (
  select p.*, (p.w_ln + prm.line_k * p.p_st) / (p.t_ln + prm.line_k) as p_ln from p_station p cross join prm
),
p_time as (
  select p.*, (p.w_lt + prm.tod_k * p.p_ln) / (p.t_lt + prm.tod_k) as p_lt from p_line p cross join prm
),
p_train as (
  select p.*,
         case when p.t_own > 0
              then (1 - p.t_own / (p.t_own + prm.own_k)) * p.p_lt + (p.t_own / (p.t_own + prm.own_k)) * (p.w_own / p.t_own)
              else p.p_lt end as p_tr
  from p_time p cross join prm
),
blk as (
  select c.case_id, b.key as track, (b.value->>'gap')::numeric as gap, b.value->>'who' as who
  from c cross join lateral jsonb_each(c.blockers) b
),
scored as (
  select p.case_id, p.track, p.n_own,
         p.p_tr * case when bl.gap is null then 1
                       when bl.gap >= -prm.near_window then prm.block_near
                       else prm.block_far end as score,
         bl.who
  from p_train p cross join prm
  left join blk bl on bl.case_id = p.case_id and bl.track = p.track
)
select s.case_id, s.track, round(s.score / nullif(sum(s.score) over (partition by s.case_id), 0), 4), s.n_own, s.who
from scored s;
$$;

create or replace function penn.score_cases(p_cases jsonb, p_params jsonb)
returns table (case_id text, track text, probability numeric, history_n int, occupied_by text)
language plpgsql stable as $$
begin
  if coalesce(p_params->>'model', 'v1') = 'v2' then
    return query select * from penn.score_cases_v2(p_cases, p_params);
  else
    return query select * from penn.score_cases_v1(p_cases, p_params);
  end if;
end $$;

-- Replay scoring (eval_model), now also reporting top-4 hits and how confident the top pick looked (for calibration).
create or replace function penn.eval_model(p_params jsonb, p_days int default 28, p_limit int default 1500, p_skip_days int default 0)
returns table (cases int, top1 numeric, top2 numeric, top4 numeric, logloss numeric, avg_top_p numeric)
language sql stable as $$
with picked as (
  select l.service_date || ':' || l.train_id as case_id, d.track as actual,
         jsonb_build_object('case_id', l.service_date || ':' || l.train_id, 'train_id', l.train_id,
           'line_code', l.line_code, 'destination', l.destination, 'sched_dep', l.sched_dep,
           'eff_dep', l.eff_dep, 'asof', l.logged_at, 'blockers', l.blockers) as c
  from penn.prediction_log l
  join penn.departures d on d.service_date = l.service_date and d.train_id = l.train_id
  where d.track is not null
    and l.service_date >= (now() at time zone 'America/New_York')::date - p_days
    and l.service_date <  (now() at time zone 'America/New_York')::date - p_skip_days + 1
  order by l.service_date desc, l.sched_dep desc
  limit p_limit
),
sc as (
  select s.*, row_number() over (partition by s.case_id order by s.probability desc, s.track) as rk
  from penn.score_cases((select jsonb_agg(c) from picked), p_params) s
),
per as (
  select p.case_id,
         bool_or(s.rk = 1 and s.track = p.actual)  as hit1,
         bool_or(s.rk <= 2 and s.track = p.actual) as hit2,
         bool_or(s.rk <= 4 and s.track = p.actual) as hit4,
         max(case when s.track = p.actual then s.probability end) as p_actual,
         max(case when s.rk = 1 then s.probability end) as p_top,
         count(s.case_id) > 0 as has_pred
  from picked p left join sc s on s.case_id = p.case_id
  group by p.case_id
)
select count(*)::int,
       round(avg(coalesce(hit1, false)::int), 4),
       round(avg(coalesce(hit2, false)::int), 4),
       round(avg(coalesce(hit4, false)::int), 4),
       round(avg(-ln(case when not has_pred then 1.0 / 12 else greatest(coalesce(p_actual, 0), 0.001) end)), 4),
       round(avg(p_top), 4)
from per;
$$;
