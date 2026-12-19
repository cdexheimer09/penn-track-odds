-- 2026-12-19: add trains heading into New York Penn to the board feed (public.penn_board).
-- Adds two keys only; every existing key is unchanged:
--   inbound:         up to 20 eastbound trains bound for Penn, soonest first:
--                    {train_id, line, next_stop, min_late, at_penn, eta}
--                    eta = scheduled time at New York + current delay, when known (null otherwise).
--   inbound_updated: time of the latest position poll used (null if the position log is stale > 6 min).
-- Source: the experimental position log (sql/10). A train counts as Penn-bound when its next stop is
-- New York, when that train number has shown New York as its next stop in the last 21 days, or when it is
-- a Northeast Corridor train. Coverage fills in as each train number builds history (about a week).
-- Not yet linked to departures: which inbound becomes which outbound still needs a few weeks of data.
-- Cost: penn.inbound_now() ~2 ms; penn_board ~48 ms warm.

create or replace function penn.inbound_now()
 returns jsonb language sql stable as $$
with last_poll as (
  select max(polled_at) as t from penn.vehicle_positions where polled_at > now() - interval '6 minutes'
),
cur as (
  select v.* from penn.vehicle_positions v, last_poll
  where v.polled_at = last_poll.t and v.eastbound
),
ny_sched as (  -- scheduled New York arrival (time of day) each train number has shown before; same daytype preferred
  select distinct on (h.train_id) h.train_id,
         (h.sched_dep at time zone 'America/New_York')::time as ny_time
  from penn.vehicle_positions h
  where h.train_id in (select train_id from cur)
    and h.eastbound and h.next_stop = 'New York'
    and h.polled_at > now() - interval '21 days'
  order by h.train_id,
           (extract(isodow from h.polled_at at time zone 'America/New_York') in (6, 7))
             = (extract(isodow from now() at time zone 'America/New_York') in (6, 7)) desc,
           h.polled_at desc
),
x as (
  select c.train_id, c.line, c.next_stop,
         greatest(0, round(coalesce(c.sec_late, 0) / 60.0))::int as min_late,
         c.next_stop = 'New York' and c.track_ckt like 'AA-%' as at_penn,
         case when c.next_stop = 'New York' then c.sched_dep + make_interval(secs => greatest(coalesce(c.sec_late, 0), 0))
              when s.ny_time is not null then
                (((now() at time zone 'America/New_York')::date + s.ny_time) at time zone 'America/New_York')
                + case when ((now() at time zone 'America/New_York')::date + s.ny_time) at time zone 'America/New_York' < now() - interval '3 hours'
                       then interval '1 day' else interval '0' end
                + make_interval(secs => greatest(coalesce(c.sec_late, 0), 0))
         end as eta
  from cur c left join ny_sched s using (train_id)
  where c.next_stop = 'New York' or s.ny_time is not null or c.line = 'Northeast Corridor Line'
)
select coalesce(jsonb_agg(jsonb_build_object('train_id', train_id, 'line', line, 'next_stop', next_stop,
                                             'min_late', min_late, 'at_penn', at_penn, 'eta', eta)
                          order by eta nulls last), '[]'::jsonb)
from (select * from x where eta is null or eta < now() + interval '3 hours' order by eta nulls last limit 20) y;
$$;

CREATE OR REPLACE FUNCTION public.penn_board()
 RETURNS json
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'penn', 'pg_temp'
AS $function$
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
                order by published_at desc limit 4) x), '[]'::json),
    'inbound', penn.inbound_now(),
    'inbound_updated', (select max(polled_at) from penn.vehicle_positions where polled_at > now() - interval '6 minutes')
  );
$function$;
