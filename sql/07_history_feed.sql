-- History page feed: every NJ Transit train whose track has been announced on a given day,
-- with the app's final prediction before the announcement and whether it was right.
-- Read-only; no credentials or other tables exposed.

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
         l.params_version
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
             group by 1) x), '[]'::json)
);
$$;

revoke all on function public.penn_history(date) from public;
grant execute on function public.penn_history(date) to anon, authenticated;
