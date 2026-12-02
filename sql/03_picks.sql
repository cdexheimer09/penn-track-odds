-- Track picks: anyone on the site can guess a train's track before it's posted.
-- No points. Each phone gets a random id (kept in its browser) so it can change its own pick;
-- everyone else's picks are only ever shown as totals.

create table if not exists penn.picks (
  service_date  date not null,
  train_id      text not null,
  device_id     uuid not null,
  track         text not null,
  picked_at     timestamptz not null default now(),
  changes       int not null default 0,
  primary key (service_date, train_id, device_id)
);
create index if not exists picks_device_idx on penn.picks (device_id, service_date);
alter table penn.picks enable row level security;

-- Place, change or clear (p_track null) a pick. Open only while the train is on the board without a track.
create or replace function public.penn_pick(p_train text, p_track text, p_device uuid)
returns json
language plpgsql volatile security definer
set search_path = penn, pg_temp
as $$
declare
  b        record;
  v_date   date;
  n_dev    int;
  n_train  int;
  n_all    int;
begin
  if p_device is null or p_train is null or p_train !~ '^[A-Za-z0-9]{1,8}$' then
    return json_build_object('ok', false, 'reason', 'bad_request');
  end if;
  if p_track is not null and (p_track !~ '^[0-9]{1,2}$' or p_track::int not between 1 and 21) then
    return json_build_object('ok', false, 'reason', 'bad_track');
  end if;

  select * into b from penn.board
  where train_id = upper(p_train) and not is_amtrak and track is null
    and coalesce(status, '') !~* 'departed|cancel'
    and sched_dep + make_interval(secs => coalesce(sec_late, 0)) > now();
  if not found then
    return json_build_object('ok', false, 'reason', 'closed');   -- posted, departed, or not on the board
  end if;
  v_date := (b.sched_dep at time zone 'America/New_York')::date;

  if p_track is null then
    delete from penn.picks where service_date = v_date and train_id = b.train_id and device_id = p_device;
  else
    -- Generous limits that only matter if someone tries to flood the page.
    select count(*) into n_dev   from penn.picks where device_id = p_device and service_date = v_date;
    select count(*) into n_train from penn.picks where service_date = v_date and train_id = b.train_id;
    select count(*) into n_all   from penn.picks where service_date = v_date;
    if not exists (select 1 from penn.picks where service_date = v_date and train_id = b.train_id and device_id = p_device)
       and (n_dev >= 80 or n_train >= 1000 or n_all >= 20000) then
      return json_build_object('ok', false, 'reason', 'limit');
    end if;

    insert into penn.picks as p (service_date, train_id, device_id, track)
    values (v_date, b.train_id, p_device, p_track)
    on conflict (service_date, train_id, device_id) do update
      set track = excluded.track, picked_at = now(), changes = p.changes + 1
      where p.changes < 30;
  end if;

  return json_build_object(
    'ok', true, 'train_id', b.train_id,
    'my_pick', (select track from penn.picks where service_date = v_date and train_id = b.train_id and device_id = p_device),
    'crowd', coalesce((select json_object_agg(track, n) from (
               select track, count(*) n from penn.picks where service_date = v_date and train_id = b.train_id group by track) c), '{}'::json));
end $$;

-- Everything the Picks page needs, for one phone.
create or replace function public.penn_picks(p_device uuid)
returns json
language sql stable security definer
set search_path = penn, pg_temp
as $$
with today as (select (now() at time zone 'America/New_York')::date as d),
crowd as (
  select p.service_date, p.train_id,
         json_object_agg(p.track, p.n) as tallies, sum(p.n)::int as total,
         (array_agg(p.track order by p.n desc, p.track))[1] as top
  from (select service_date, train_id, track, count(*) n from penn.picks
        where service_date >= (select d from today) - 1 group by 1, 2, 3) p
  group by 1, 2
),
mine as (
  select service_date, train_id, track from penn.picks
  where device_id = p_device and service_date >= (select d from today) - 1
),
open_trains as (
  select b.train_id, b.line_code, b.line_name, b.destination, b.sched_dep, b.sec_late, b.status,
         coalesce(l.probs, '[]'::jsonb) as probs,
         coalesce(c.tallies, '{}'::json) as crowd, coalesce(c.total, 0) as crowd_n,
         m.track as my_pick
  from penn.board b
  left join penn.prediction_log l on l.service_date = (b.sched_dep at time zone 'America/New_York')::date and l.train_id = b.train_id
  left join crowd c on c.service_date = (b.sched_dep at time zone 'America/New_York')::date and c.train_id = b.train_id
  left join mine m  on m.service_date = (b.sched_dep at time zone 'America/New_York')::date and m.train_id = b.train_id
  where not b.is_amtrak and b.track is null
    and coalesce(b.status, '') !~* 'departed|cancel'
    and b.sched_dep + make_interval(secs => coalesce(b.sec_late, 0)) > now()
),
results as (
  select d.train_id, d.line_code, d.destination, d.sched_dep, d.track as actual,
         m.track as my_pick, c.top as crowd_top, coalesce(c.total, 0) as crowd_n, l.top_track as model_top
  from penn.departures d
  left join mine m  on m.service_date = d.service_date and m.train_id = d.train_id
  left join crowd c on c.service_date = d.service_date and c.train_id = d.train_id
  left join penn.prediction_log l on l.service_date = d.service_date and l.train_id = d.train_id
  where d.service_date = (select d from today) and not d.is_amtrak and d.track is not null
    and (m.track is not null or c.total > 0)
  order by d.sched_dep desc
  limit 40
)
select json_build_object(
  'open',    coalesce((select json_agg(o order by o.sched_dep) from open_trains o), '[]'::json),
  'results', coalesce((select json_agg(r order by r.sched_dep desc) from results r), '[]'::json),
  'last_ok', (select max(polled_at) from penn.poll_log where ok)
);
$$;

revoke all on function public.penn_pick(text, text, uuid) from public;
revoke all on function public.penn_picks(uuid) from public;
grant execute on function public.penn_pick(text, text, uuid) to anon, authenticated;
grant execute on function public.penn_picks(uuid) to anon, authenticated;

-- Picks are only interesting for a while; keep 60 days.
select cron.unschedule(jobid) from cron.job where jobname = 'penn-trim-picks';
select cron.schedule('penn-trim-picks', '45 8 * * *', $$delete from penn.picks where service_date < current_date - 60$$);
