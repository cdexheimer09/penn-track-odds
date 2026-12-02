-- Penn Track Odds: prediction log, accuracy scoring, and weekly self-tuning.
--
-- One scoring function (penn.score_cases) is shared by live predictions and by the weekly
-- replay, so the tuner evaluates exactly the logic the app shows. Its settings live in
-- penn.model_params; the tuner nudges them and adopts a new version only when it would
-- have scored clearly better on the last four weeks of logged predictions.

-- ---------------------------------------------------------------------------
-- Settings, with version history
create table if not exists penn.model_params (
  version     serial primary key,
  params      jsonb not null,
  active      boolean not null default false,
  created_at  timestamptz not null default now(),
  note        text
);
alter table penn.model_params enable row level security;

insert into penn.model_params (params, active, note)
select '{
  "own_decay": 45, "own_window": 120, "daytype_mismatch": 0.35,
  "sim_weight": 0.3, "sim_decay": 30, "sim_window": 60, "sim_minutes": 45,
  "prior": 0.05, "block_near": 0.03, "block_far": 0.5, "near_window": 10
}'::jsonb, true, 'Starting settings'
where not exists (select 1 from penn.model_params);

create or replace function penn.active_params()
returns jsonb language sql stable as $$
  select params from penn.model_params where active order by version desc limit 1
$$;

create or replace function penn.active_version()
returns int language sql stable as $$
  select version from penn.model_params where active order by version desc limit 1
$$;

-- ---------------------------------------------------------------------------
-- What the app predicted, per train per day. Rewritten each minute until the track is posted,
-- so the stored row is the last prediction a rider saw before the real track went up.
create table if not exists penn.prediction_log (
  service_date     date not null,
  train_id         text not null,
  first_logged_at  timestamptz not null default now(),
  logged_at        timestamptz not null default now(),
  minutes_before   int,            -- minutes until departure when logged
  line_code        text,
  destination      text,
  sched_dep        timestamptz,
  eff_dep          timestamptz,
  blockers         jsonb,          -- tracks in use then: {"7": {"gap": -12.0, "who": "Amtrak A171 9:22"}}
  probs            jsonb,          -- [{"t": "2", "p": 0.64}, ...] highest first; [] when still learning
  top_track        text,
  top_prob         numeric,
  params_version   int,
  primary key (service_date, train_id)
);
alter table penn.prediction_log enable row level security;

-- Each weekly tuning run, kept or not.
create table if not exists penn.tuning_runs (
  id             bigserial primary key,
  ran_at         timestamptz not null default now(),
  cases          int,
  from_version   int,
  base_top1      numeric,
  base_logloss   numeric,
  best_top1      numeric,
  best_logloss   numeric,
  check_cases        int,
  check_base_top1    numeric,
  check_base_logloss numeric,
  check_best_top1    numeric,
  check_best_logloss numeric,
  adopted        boolean,
  new_version    int,
  best_params    jsonb,
  note           text
);
alter table penn.tuning_runs enable row level security;

-- ---------------------------------------------------------------------------
-- Scoring. A "case" is one train at one moment:
--   {case_id, train_id, line_code, destination, sched_dep, eff_dep, asof, blockers}
-- Only history from days before asof counts, so replays never peek at the answer.
create or replace function penn.score_cases(p_cases jsonb, p_params jsonb)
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

-- Live cases for train numbers: from the board when listed (with the tracks in use right now),
-- otherwise from the train's most recent day (no live blockers).
create or replace function penn.cases_for(p_trains text[])
returns jsonb language sql stable as $$
with me as (
  select distinct on (x.train_id) x.*
  from (
    select b.train_id, b.line_code, b.destination, b.sched_dep, b.sec_late, 1 as pri
    from penn.board b where b.train_id = any (p_trains)
    union all
    select d.train_id, d.line_code, d.destination, d.sched_dep, d.sec_late, 2
    from penn.departures d where d.train_id = any (p_trains)
  ) x
  order by x.train_id, x.pri, x.sched_dep desc
),
cases as (
  select m.train_id as case_id, m.train_id, m.line_code, m.destination, m.sched_dep,
         m.sched_dep + make_interval(secs => coalesce(m.sec_late, 0)) as eff_dep,
         now() as asof,
         case when m.pri = 1 then (
           select jsonb_object_agg(t.track, jsonb_build_object('gap', round(t.gap, 1), 'who', t.who))
           from (
             select b.track,
                    max(extract(epoch from (b.sched_dep + make_interval(secs => coalesce(b.sec_late, 0)))
                                         - (m.sched_dep + make_interval(secs => coalesce(m.sec_late, 0)))) / 60) as gap,
                    string_agg(case when b.is_amtrak then 'Amtrak ' else '' end || b.train_id || ' '
                               || to_char(b.sched_dep at time zone 'America/New_York', 'FMHH12:MI'), ', ' order by b.sched_dep) as who
             from penn.board b
             where b.track is not null and b.train_id <> m.train_id
               and coalesce(b.status, '') !~* 'departed|cancel'
             group by b.track
           ) t
         ) end as blockers
  from me m
)
select coalesce(jsonb_agg(to_jsonb(cases)), '[]'::jsonb) from cases;
$$;

-- Track odds for one train (detail view).
create or replace function penn.predict(p_train text)
returns table (track text, probability numeric, history_n int, occupied_by text, basis text)
language sql stable as $$
with posted as (
  select b.track from penn.board b where b.train_id = p_train and b.track is not null limit 1
),
s as (
  select * from penn.score_cases(penn.cases_for(array[p_train]), penn.active_params())
  where not exists (select 1 from posted)
)
select * from (
  select p.track, 1.0::numeric, 0, null::text, 'posted' from posted p
  union all
  select s.track, s.probability, s.history_n, s.occupied_by,
         case when sum(s.history_n) over () > 0 then 'history' else 'similar trains' end
  from s
) r(track, probability, history_n, occupied_by, basis)
order by probability desc, (case when track ~ '^\d+$' then track::int end) nulls last;
$$;

-- Record the current odds for every NJT train on the board that has no track yet.
create or replace function penn.log_predictions()
returns int language plpgsql as $$
declare
  v_cases jsonb;
  v_ver   int := penn.active_version();
  n       int;
begin
  select penn.cases_for(array_agg(b.train_id)) into v_cases
  from penn.board b
  where not b.is_amtrak and b.track is null and coalesce(b.status, '') !~* 'departed|cancel';
  if v_cases is null or jsonb_array_length(v_cases) = 0 then return 0; end if;

  insert into penn.prediction_log as l
    (service_date, train_id, logged_at, minutes_before, line_code, destination, sched_dep, eff_dep,
     blockers, probs, top_track, top_prob, params_version)
  select (c.sched_dep at time zone 'America/New_York')::date, c.train_id, now(),
         round(extract(epoch from c.eff_dep - now()) / 60)::int,
         c.line_code, c.destination, c.sched_dep, c.eff_dep, coalesce(c.blockers, '{}'::jsonb),
         coalesce(a.probs, '[]'::jsonb), a.probs->0->>'t', (a.probs->0->>'p')::numeric, v_ver
  from jsonb_to_recordset(v_cases) as c(case_id text, train_id text, line_code text, destination text,
                                        sched_dep timestamptz, eff_dep timestamptz, asof timestamptz, blockers jsonb)
  left join (
    select s.case_id, jsonb_agg(jsonb_build_object('t', s.track, 'p', s.probability) order by s.probability desc, s.track) as probs
    from penn.score_cases(v_cases, penn.active_params()) s
    group by s.case_id
  ) a on a.case_id = c.case_id
  on conflict (service_date, train_id) do update set
    logged_at      = excluded.logged_at,
    minutes_before = excluded.minutes_before,
    eff_dep        = excluded.eff_dep,
    blockers       = excluded.blockers,
    probs          = excluded.probs,
    top_track      = excluded.top_track,
    top_prob       = excluded.top_prob,
    params_version = excluded.params_version;
  get diagnostics n = row_count;
  return n;
end $$;

-- The board the pages show: posted tracks, or the latest logged odds.
create or replace function penn.upcoming()
returns table (train_id text, line_name text, destination text, sched_dep timestamptz, sec_late int,
               status text, track text, top_track text, top_prob numeric, second_track text, second_prob numeric,
               polled_at timestamptz)
language sql stable as $$
  select b.train_id, b.line_name, b.destination, b.sched_dep, b.sec_late, b.status, b.track,
         l.top_track, l.top_prob, l.probs->1->>'t', (l.probs->1->>'p')::numeric, b.polled_at
  from penn.board b
  left join penn.prediction_log l
    on b.track is null
   and l.service_date = (b.sched_dep at time zone 'America/New_York')::date
   and l.train_id = b.train_id
  where not b.is_amtrak
  order by b.sched_dep;
$$;

-- Ingest one poll, then log predictions (a logging problem never blocks the board).
create or replace function penn.ingest(p_items jsonb)
returns int language plpgsql as $$
declare n int;
begin
  insert into penn.departures as d
    (service_date, train_id, line_code, line_name, destination, sched_dep, track,
     track_posted_at, status, sec_late, is_amtrak)
  select distinct on (i->>'train_id') ((i->>'sched_dep')::timestamptz at time zone 'America/New_York')::date,
         i->>'train_id', i->>'line_code', i->>'line_name', i->>'destination',
         (i->>'sched_dep')::timestamptz, nullif(i->>'track',''),
         case when nullif(i->>'track','') is not null then now() end,
         i->>'status', (i->>'sec_late')::int, coalesce((i->>'is_amtrak')::boolean,false)
  from jsonb_array_elements(p_items) i
  where i->>'train_id' is not null and i->>'sched_dep' is not null
  on conflict (service_date, train_id) do update set
    track           = coalesce(excluded.track, d.track),
    track_posted_at = case when d.track is distinct from excluded.track and excluded.track is not null
                           then now() else d.track_posted_at end,
    status          = coalesce(excluded.status, d.status),
    sec_late        = coalesce(excluded.sec_late, d.sec_late),
    line_name       = coalesce(excluded.line_name, d.line_name),
    destination     = coalesce(excluded.destination, d.destination),
    last_seen       = now();
  get diagnostics n = row_count;
  insert into penn.poll_log (ok, n) values (true, n);

  begin
    perform penn.log_predictions();
  exception when others then
    insert into penn.poll_log (ok, n, message) values (true, n, 'prediction log skipped: ' || left(sqlerrm, 200));
  end;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- Accuracy of what the app actually showed (the last odds before each track was posted).
create or replace view penn.accuracy_daily as
select l.service_date,
       count(*)                                                          as trains,
       count(*) filter (where l.top_track is not null)                   as predicted,
       round(avg((l.top_track = d.track)::int) filter (where l.top_track is not null), 3) as top_pick_right,
       round(avg(coalesce(d.track in (l.probs->0->>'t', l.probs->1->>'t'), false)::int) filter (where l.top_track is not null), 3) as top_two_right,
       round(avg(l.minutes_before) filter (where l.top_track is not null), 1) as avg_minutes_before
from penn.prediction_log l
join penn.departures d on d.service_date = l.service_date and d.train_id = l.train_id
where d.track is not null
group by l.service_date;

create or replace function penn.accuracy_summary(p_days int default 7)
returns json language sql stable as $$
  select json_build_object(
    'days', p_days,
    'n', count(*),
    'top1', round(avg(coalesce(l.top_track = d.track, false)::int), 3),
    'top2', round(avg(coalesce(d.track in (l.probs->0->>'t', l.probs->1->>'t'), false)::int), 3),
    'version', penn.active_version())
  from penn.prediction_log l
  join penn.departures d on d.service_date = l.service_date and d.train_id = l.train_id
  where d.track is not null and l.top_track is not null
    and l.service_date >= (now() at time zone 'America/New_York')::date - p_days;
$$;

-- ---------------------------------------------------------------------------
-- Replay logged cases (newest first) under a set of settings and score them.
-- logloss: average -ln(probability given to the track that was posted). Lower is better.
-- A train the settings can't predict counts as a uniform 1-in-12 guess, so settings can't
-- win by simply declining to predict.
-- p_skip_days leaves out the most recent days (used to hold back a check week the tuner never sees).
drop function if exists penn.eval_params(jsonb, int, int);
create or replace function penn.eval_params(p_params jsonb, p_days int default 28, p_limit int default 1500, p_skip_days int default 0)
returns table (cases int, top1 numeric, top2 numeric, logloss numeric)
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
         max(case when s.track = p.actual then s.probability end) as p_actual,
         count(s.case_id) > 0 as has_pred
  from picked p left join sc s on s.case_id = p.case_id
  group by p.case_id
)
select count(*)::int,
       round(avg(coalesce(hit1, false)::int), 4),
       round(avg(coalesce(hit2, false)::int), 4),
       round(avg(-ln(case when not has_pred then 1.0 / 12 else greatest(coalesce(p_actual, 0), 0.001) end)), 4)
from per;
$$;

-- Weekly: nudge each setting up and down, keep any change that improves the replay score,
-- and adopt the result only if it beats the current settings by at least 0.5%.
create or replace function penn.tune(p_days int default 28, p_limit int default 1500, p_min_cases int default 300)
returns json language plpgsql as $$
declare
  cur      jsonb := penn.active_params();
  cur_ver  int   := penn.active_version();
  best     jsonb;
  base     record;
  best_r   record;
  chk_base record;
  chk_best record;
  r        record;
  k        text;
  m        numeric;
  v        numeric;
  cand     jsonb;
  new_ver  int;
  adopted  boolean := false;
  keys     text[] := array['own_decay','own_window','daytype_mismatch','sim_weight','sim_decay','sim_window',
                             'sim_minutes','prior','block_near','block_far','near_window'];
begin
  -- Search on days 8..p_days; the most recent 7 days are held back as an unseen check.
  select * into base from penn.eval_params(cur, p_days, p_limit, 7);
  select * into chk_base from penn.eval_params(cur, 6, p_limit, 0);
  if base.cases < p_min_cases or chk_base.cases < 100 then
    insert into penn.tuning_runs (cases, from_version, base_top1, base_logloss, adopted, note)
    values (base.cases, cur_ver, base.top1, base.logloss, false,
            format('Not enough finished predictions yet (%s tuning + %s check; need %s + 100)',
                   base.cases, chk_base.cases, p_min_cases));
    return json_build_object('adopted', false, 'cases', base.cases, 'check_cases', chk_base.cases, 'note', 'not enough data');
  end if;

  best := cur; best_r := base;
  foreach k in array keys loop
    foreach m in array array[0.5, 0.75, 1.33, 2.0] loop
      v := (best->>k)::numeric * m;
      -- keep settings in sensible ranges
      if k in ('daytype_mismatch','block_near','block_far') then v := least(v, 1); end if;
      if k in ('own_window','sim_window') then v := least(greatest(round(v), 7), 365); end if;
      if k in ('sim_minutes','near_window') then v := least(greatest(round(v), 2), 180); end if;
      if k in ('own_decay','sim_decay') then v := least(greatest(round(v, 1), 3), 365); end if;
      v := round(v, 4);
      if v = (best->>k)::numeric then continue; end if;
      cand := jsonb_set(best, array[k], to_jsonb(v));
      select * into r from penn.eval_params(cand, p_days, p_limit, 7);
      if r.logloss < best_r.logloss then best := cand; best_r := r; end if;
    end loop;
  end loop;

  -- Adopt only if the odds are clearly more accurate on the tuning weeks AND on the held-back week
  -- it never saw, and the top pick is right at least as often on that week.
  select * into chk_best from penn.eval_params(best, 6, p_limit, 0);
  if best_r.logloss < base.logloss * 0.995 and chk_best.logloss < chk_base.logloss * 0.995
     and chk_best.top1 >= chk_base.top1 then
    update penn.model_params set active = false where active;
    insert into penn.model_params (params, active, note)
    values (best, true, format('Tuned on %s trains, checked on %s more: top pick %s%% -> %s%% on the check week',
            base.cases, chk_base.cases, round(chk_base.top1 * 100, 1), round(chk_best.top1 * 100, 1)))
    returning version into new_ver;
    adopted := true;
  end if;

  insert into penn.tuning_runs (cases, from_version, base_top1, base_logloss, best_top1, best_logloss,
                                check_cases, check_base_top1, check_base_logloss, check_best_top1, check_best_logloss,
                                adopted, new_version, best_params, note)
  values (base.cases, cur_ver, base.top1, base.logloss, best_r.top1, best_r.logloss,
          chk_base.cases, chk_base.top1, chk_base.logloss, chk_best.top1, chk_best.logloss,
          adopted, new_ver, best,
          case when adopted then 'Adopted new settings'
               when best_r.logloss < base.logloss * 0.995 then 'Kept current settings (gain did not hold up on the check week, or top pick got worse)'
               else 'Kept current settings (no clear improvement)' end);

  return json_build_object('adopted', adopted, 'cases', base.cases, 'check_cases', chk_base.cases,
    'check_top1_before', chk_base.top1, 'check_top1_after', chk_best.top1,
    'check_logloss_before', chk_base.logloss, 'check_logloss_after', chk_best.logloss, 'new_version', new_ver);
end $$;
