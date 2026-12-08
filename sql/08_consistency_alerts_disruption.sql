-- 1) Train consistency: which train numbers really do have a usual track.
-- 2) NJ Transit rail alerts (RSS), parsed: late inbound arrivals into PSNY, line delays, suspensions, cancellations.
-- 3) A live disruption level (board delays + recent alerts), logged with every prediction so its effect on
--    accuracy can be measured before the model uses it.

alter table penn.prediction_log add column if not exists disruption jsonb;

-- ---------------------------------------------------------------------------
create or replace view penn.train_consistency as
with d as (
  select train_id, line_code, coalesce(first_track, track) as trk,
         case when extract(isodow from service_date) in (6, 7) then 'weekend' else 'weekday' end as daytype
  from penn.departures
  where not is_amtrak and track is not null
    and service_date >= (now() at time zone 'America/New_York')::date - 60
),
c as (select train_id, daytype, trk, count(*) as n from d group by 1, 2, 3),
t as (
  select train_id, daytype, sum(n)::int as trips, max(n)::int as top_n,
         (array_agg(trk order by n desc, trk))[1] as usual_track,
         (array_agg(trk order by n desc, trk))[2] as second_track,
         count(*)::int as distinct_tracks
  from c group by 1, 2
)
select t.train_id, t.daytype, (select max(line_code) from d where d.train_id = t.train_id) as line_code,
       t.trips, t.top_n, t.usual_track, t.second_track, t.distinct_tracks,
       round(t.top_n::numeric / t.trips, 3) as top_share,
       case when t.trips < 4 then 'new'
            when t.trips >= 5 and t.top_n::numeric / t.trips >= 0.7 then 'consistent'
            when t.top_n::numeric / t.trips >= 0.45 then 'mixed'
            else 'varies' end as consistency
from t;

-- ---------------------------------------------------------------------------
create table if not exists penn.alerts (
  guid          text primary key,
  feed          text not null,               -- 'rail' or 'notices'
  published_at  timestamptz,
  first_seen    timestamptz not null default now(),
  last_seen     timestamptz not null default now(),
  description   text not null,               -- as published
  is_advisory   boolean not null default false, -- long-term advisory vs. real-time alert
  kind          text,                        -- train_delay | cancel | suspension | line_delay | other
  line_code     text,
  train_id      text,
  minutes_late  int,
  psny          text                         -- 'arrival' (into NY Penn) | 'departure' (from NY Penn) | null
);
create index if not exists alerts_pub_idx on penn.alerts (published_at desc);
create index if not exists alerts_train_idx on penn.alerts (train_id, published_at desc);
alter table penn.alerts enable row level security;

create table if not exists penn.alert_fetch (feed text primary key, fetched_at timestamptz, ok boolean, message text);
alter table penn.alert_fetch enable row level security;

-- NJT dates look like "Dec 08, 2026 12:14:06 PM" (Eastern).
create or replace function penn.parse_njt_time(s text)
returns timestamptz language plpgsql immutable as $$
begin
  return (to_timestamp(s, 'Mon DD, YYYY HH12:MI:SS AM')::timestamp at time zone 'America/New_York');
exception when others then
  return null;
end $$;

-- items: [{guid, title, description, pubDate, advisory}] ; advisory = '', '0' or '1' as in the feed
create or replace function penn.ingest_alerts(p_feed text, p_items jsonb)
returns int language plpgsql as $$
declare n int;
begin
  insert into penn.alerts as a (guid, feed, published_at, description, is_advisory, kind, line_code, train_id, minutes_late, psny)
  select distinct on (x.guid)
         x.guid, p_feed,
         coalesce(penn.parse_njt_time(x."pubDate"), penn.parse_njt_time(x.title)),
         x.description,
         p_feed = 'notices' or coalesce(x.advisory, '') <> '0',
         case when x.description ~* 'cancel' then 'cancel'
              when x.description ~* 'suspend' then 'suspension'
              when x.description ~* 'train #?\s*\d+' and x.description ~* '\mlate\M|delay' then 'train_delay'
              when x.description ~* 'delay' then 'line_delay'
              else 'other' end,
         case upper(substring(x.description from '(?i)^\s*(?:update\s*\d*\s*:\s*)?(NJCL|NEC|M&E|MOBO|RVL|PVL|ACRL|MBPJ|BCL|GSL|Gladstone|Montclair-Boonton|Morris\s*&\s*Essex|North Jersey Coast|Northeast Corridor|Raritan Valley)'))
              when 'NJCL' then 'NC' when 'NORTH JERSEY COAST' then 'NC'
              when 'NEC' then 'NE' when 'NORTHEAST CORRIDOR' then 'NE'
              when 'M&E' then 'ME' when 'MOBO' then 'MC' when 'MONTCLAIR-BOONTON' then 'MC'
              when 'RVL' then 'RV' when 'RARITAN VALLEY' then 'RV'
              when 'PVL' then 'PV' when 'ACRL' then 'AC' when 'MBPJ' then 'ML' when 'BCL' then 'BC'
              when 'GSL' then 'GS' when 'GLADSTONE' then 'GS'
              else case when x.description ~* '^\s*(?:update\s*\d*\s*:\s*)?morris\s*&\s*essex' then 'ME' end end,
         substring(x.description from '(?i)train\s*#\s*(\d{1,5})'),
         nullif(substring(x.description from '(?i)up to\s*(\d{1,3})\s*min'), '')::int,
         case when x.description ~* '(arrival|arriving)\s+(into|in|at)\s+(PSNY|NY Penn|New York|Penn Station New York)' then 'arrival'
              when x.description ~* '(departure|departing)\s+(from)\s+(PSNY|NY Penn|New York|Penn Station New York)' then 'departure' end
  from jsonb_to_recordset(p_items) as x(guid text, title text, description text, "pubDate" text, advisory text)
  where x.guid is not null and x.description is not null
  on conflict (guid) do update set last_seen = now(), description = excluded.description;
  get diagnostics n = row_count;
  insert into penn.alert_fetch (feed, fetched_at, ok, message) values (p_feed, now(), true, n || ' items')
  on conflict (feed) do update set fetched_at = now(), ok = true, message = excluded.message;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- Live disruption level from the board's delays plus real-time alerts from the last 60 minutes.
create or replace function penn.disruption_now()
returns jsonb language sql stable as $$
with b as (
  select * from penn.board where not is_amtrak and coalesce(status, '') !~* 'departed|cancel'
),
s as (
  select count(*) as n,
         count(*) filter (where sec_late >= 600) as late10,
         count(*) filter (where sec_late >= 900) as late15,
         coalesce(max(sec_late), 0) / 60.0 as max_late
  from b
),
al as (
  select * from penn.alerts
  where not is_advisory and published_at > now() - interval '60 minutes'
),
a as (
  select count(*) filter (where kind = 'train_delay' and psny = 'arrival') as late_arrivals,
         coalesce(max(minutes_late) filter (where psny = 'arrival'), 0) as max_arrival_late,
         count(*) filter (where kind in ('suspension')) as suspensions,
         count(*) filter (where kind = 'line_delay') as line_delays,
         count(*) filter (where kind = 'cancel') as cancels
  from al
),
lines as (
  select line_code, count(*) as n from (
    select line_code from b where sec_late >= 600
    union all select line_code from al where line_code is not null and kind <> 'other'
  ) x where line_code is not null group by 1
)
select jsonb_build_object(
  'level', case
     when a.suspensions > 0 or s.max_late >= 45 or (s.n > 0 and s.late15 >= greatest(4, s.n * 0.3)) then 'major'
     when s.late10 >= 3 or s.max_late >= 20 or a.line_delays > 0 or a.late_arrivals >= 2 or a.max_arrival_late >= 30 then 'delays'
     else 'normal' end,
  'trains', s.n, 'late10', s.late10, 'max_late_min', round(s.max_late),
  'late_arrivals', a.late_arrivals, 'max_arrival_late', a.max_arrival_late,
  'line_delays', a.line_delays, 'suspensions', a.suspensions, 'cancels', a.cancels,
  'lines', coalesce((select jsonb_object_agg(line_code, n) from lines), '{}'::jsonb))
from s, a;
$$;

-- Log predictions with the disruption level at that moment.
create or replace function penn.log_predictions()
returns int language plpgsql as $$
declare
  v_cases jsonb;
  v_ver   int := penn.active_version();
  v_dis   jsonb;
  n       int;
begin
  select penn.cases_for(array_agg(b.train_id)) into v_cases
  from penn.board b
  where not b.is_amtrak and b.track is null and coalesce(b.status, '') !~* 'departed|cancel';
  if v_cases is null or jsonb_array_length(v_cases) = 0 then return 0; end if;

  begin
    v_dis := penn.disruption_now();
  exception when others then
    v_dis := null;
  end;

  insert into penn.prediction_log as l
    (service_date, train_id, logged_at, minutes_before, line_code, destination, sched_dep, eff_dep,
     blockers, probs, top_track, top_prob, params_version, disruption)
  select (c.sched_dep at time zone 'America/New_York')::date, c.train_id, now(),
         round(extract(epoch from c.eff_dep - now()) / 60)::int,
         c.line_code, c.destination, c.sched_dep, c.eff_dep, coalesce(c.blockers, '{}'::jsonb),
         coalesce(a.probs, '[]'::jsonb), a.probs->0->>'t', (a.probs->0->>'p')::numeric, v_ver, v_dis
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
    params_version = excluded.params_version,
    disruption     = excluded.disruption;
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- Board feed: adds each train's usual track / consistency and the live disruption level.
create or replace function public.penn_board()
returns json
language sql stable security definer
set search_path = penn, pg_temp
as $$
  select json_build_object(
    'rows', coalesce((select json_agg(u order by u.sched_dep) from (
              select u.train_id, u.line_name, u.destination, u.sched_dep, u.sec_late, u.status, u.track,
                     u.top_track, u.top_prob, u.second_track, u.second_prob, b.line_code,
                     tc.usual_track, tc.top_n as usual_n, tc.trips, tc.consistency, tc.daytype
              from penn.upcoming() u
              join penn.board b using (train_id)
              left join penn.train_consistency tc
                on tc.train_id = u.train_id
               and tc.daytype = case when extract(isodow from u.sched_dep at time zone 'America/New_York') in (6, 7) then 'weekend' else 'weekday' end
            ) u), '[]'::json),
    'last_ok', (select max(polled_at) from penn.poll_log where ok),
    'feed_state', (select case
                     when message like 'NJT_USERNAME%' then 'no_login'
                     when message like 'NJT login failed%' or message like 'Waiting to retry%' then 'login_failed'
                     else 'error' end
                   from penn.poll_log where not ok
                     and polled_at > coalesce((select max(polled_at) from penn.poll_log where ok), '-infinity')
                   order by id desc limit 1),
    'days', (select count(distinct service_date) from penn.departures),
    'trains_seen', (select count(*) from penn.departures),
    'accuracy', penn.accuracy_summary(7),
    'disruption', penn.disruption_now(),
    'alerts', coalesce((select json_agg(x order by x.published_at desc) from (
                select published_at, description, kind, line_code
                from penn.alerts
                where not is_advisory and kind <> 'other' and published_at > now() - interval '60 minutes'
                order by published_at desc limit 4) x), '[]'::json)
  );
$$;
revoke all on function public.penn_board() from public;
grant execute on function public.penn_board() to anon, authenticated;

-- History feed: adds the disruption level each prediction was made under, and the day's most consistent trains.
create or replace function public.penn_history(p_date date default null)
returns json
language sql stable security definer
set search_path = penn, pg_temp
as $$
with day as (
  select coalesce(p_date, (now() at time zone 'America/New_York')::date) as dd
),
r as (
  select d.train_id, d.line_code, d.line_name, d.destination, d.sched_dep, d.status,
         coalesce(d.first_track, d.track) as announced_track,
         nullif(d.track, coalesce(d.first_track, d.track)) as moved_to,
         round(coalesce(d.sec_late_at_post, d.sec_late, 0) / 60.0)::int as delay_min,
         case when d.posted_live then
           round(extract(epoch from (d.sched_dep + make_interval(secs => coalesce(d.sec_late_at_post, 0))) - d.track_posted_at) / 60)::int
         end as posted_min_before_dep,
         l.top_track, l.top_prob,
         l.probs->1->>'t' as second_track, (l.probs->1->>'p')::numeric as second_prob,
         (select (e->>'p')::numeric from jsonb_array_elements(l.probs) e
          where e->>'t' = coalesce(d.first_track, d.track)) as announced_prob,
         l.params_version,
         l.disruption->>'level' as disruption
  from penn.departures d
  left join penn.prediction_log l on l.service_date = d.service_date and l.train_id = d.train_id
  where d.service_date = (select dd from day) and not d.is_amtrak and d.track is not null
),
s as (
  select count(*) as announced,
         count(*) filter (where top_track is not null) as predicted,
         count(*) filter (where top_track = announced_track) as top_right,
         count(*) filter (where announced_track in (top_track, second_track)) as top2_right,
         count(*) filter (where top_track is not null and params_version = penn.active_version()) as predicted_current,
         count(*) filter (where top_track = announced_track and params_version = penn.active_version()) as top_right_current
  from r
),
dt as (
  select case when extract(isodow from (select dd from day)) in (6, 7) then 'weekend' else 'weekday' end as daytype
)
select json_build_object(
  'date', (select dd from day),
  'rows', coalesce((select json_agg(r order by r.sched_dep desc) from r), '[]'::json),
  'summary', (select row_to_json(s) from s),
  'current_version', penn.active_version(),
  'dates', coalesce((select json_agg(x order by x.service_date desc) from (
             select service_date, count(*) as n from penn.departures
             where not is_amtrak and track is not null
               and service_date >= (now() at time zone 'America/New_York')::date - 13
             group by 1) x), '[]'::json),
  'daytype', (select daytype from dt),
  'consistency', (select json_build_object(
       'with_history', count(*) filter (where consistency <> 'new'),
       'consistent', count(*) filter (where consistency = 'consistent'),
       'trains', coalesce(json_agg(json_build_object('train_id', train_id, 'line_code', line_code, 'usual_track', usual_track,
                   'top_n', top_n, 'trips', trips, 'second_track', second_track,
                   'time', (select to_char(max(d.sched_dep) at time zone 'America/New_York', 'HH24:MI') from penn.departures d where d.train_id = tc.train_id))
                   order by top_share desc, trips desc) filter (where consistency = 'consistent'), '[]'::json))
     from penn.train_consistency tc where tc.daytype = (select daytype from dt))
);
$$;
revoke all on function public.penn_history(date) from public;
grant execute on function public.penn_history(date) to anon, authenticated;

-- Keep alerts for a year (they're small); advisories that stop appearing stay as history.
select cron.unschedule(jobid) from cron.job where jobname = 'penn-trim-alerts';
select cron.schedule('penn-trim-alerts', '50 8 * * *', $$delete from penn.alerts where published_at < now() - interval '365 days'$$);
