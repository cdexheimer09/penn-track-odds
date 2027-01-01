-- 2027-01-01: Station page (station.html).
-- Timetable: NJ Transit's published rail GTFS, loaded weekly into penn.gtfs_* by the penn-gtfs edge function
-- (functions/penn-gtfs/index.ts). GTFS block_id = train number. Light rail routes (HBLR, NLR, RVLN) are left out.
-- Live status and on-time history come from penn.vehicle_positions, which now records trains in both
-- directions (penn.ingest_vehicles, same date). The live feed abbreviates station names ("Convent Stn"),
-- so penn.stop_alias maps those to timetable stops; a name is resolved against the stops of that train's trip.
-- "On time" = less than 6 minutes late (NJ Transit's own standard counts up to 5:59).
-- Tables are created with "if not exists" (penn.gtfs_* came from the migration penn_gtfs_tables).

create table if not exists penn.stop_alias (live_name text not null, stop_id text not null, primary key (live_name, stop_id));
alter table penn.stop_alias enable row level security;
insert into penn.stop_alias (live_name, stop_id) values
  ('Secaucus','38174'), ('Secaucus','38187'), ('New York','105'), ('Newark Penn','107'), ('Trenton','148'),
  ('Newark Broad','106'), ('Newark Airport','37953'), ('Pennsauken','43298'), ('Convent Stn','30'),
  ('Salisbury Mls','135'), ('Edison','38'), ('Ramsey Rt 17','38417'), ('Matawan','37169'), ('Glen Rock Boro','51'),
  ('Montclair Hts.','89'), ('Radburn-Fl','126'), ('Highland Ave.','61'), ('New Bridge Ldg','110'),
  ('North Elizab.','109'), ('Glen Rock Main','52'), ('Watchung Ave.','153'), ('Broadway-Fl','25'),
  ('Berkeley Hts','17'), ('Upp. Montclair','150'), ('Mountain Stn','97'), ('Watsessing Ave','154'),
  ('Anderson St.','5'), ('Mt. Arlington','39472'), ('Mountain Ave','95'), ('Wayne Route 23','39635'),
  ('Middletown','85'), ('Middletown','86'), ('Meadowlands','40570'), ('Montclair St U','38081'), ('Mt Tabor','94'),
  ('Mount Tabor','94'), ('Mt. Olive','93'), ('Hamilton','32905'), ('Jersey Ave.','32906'), ('Princeton Jct.','125')
on conflict do nothing;

-- Rail routes only.
create or replace function penn.gtfs_is_rail(p_route text) returns boolean language sql stable as $f$
  select coalesce((select short_name not in ('HBLR', 'NLR', 'RVLN') from penn.gtfs_routes where route_id = p_route), false)
$f$;

-- GTFS clock time ("HH:MM:SS", may pass 24:00) on a service date, as a timestamp in New York time.
create or replace function penn.gtfs_ts(p_date date, p_hms text) returns timestamptz language sql immutable as $f$
  select case when p_hms is null then null else (p_date::timestamp + p_hms::interval) at time zone 'America/New_York' end
$f$;

-- Trips running on a service date (rail only).
create or replace function penn.gtfs_trips_on(p_date date)
returns table (trip_id text, train_no text, route_id text, headsign text)
language sql stable as $f$
  select t.trip_id, t.block_id, t.route_id, t.headsign
  from penn.gtfs_trips t
  join penn.gtfs_calendar_dates c on c.service_id = t.service_id and c.date = p_date and c.exception_type = 1
  where penn.gtfs_is_rail(t.route_id)
$f$;

-- Which stop of a trip a live-feed station name refers to.
create or replace function penn.live_stop_seq(p_trip text, p_name text) returns int language sql stable as $f$
  select min(st.stop_sequence)
  from penn.gtfs_stop_times st join penn.gtfs_stops s on s.stop_id = st.stop_id
  where st.trip_id = p_trip
    and (upper(s.stop_name) = upper(p_name)
         or st.stop_id in (select a.stop_id from penn.stop_alias a where a.live_name = p_name))
$f$;

-- Latest live reading for a train number (last 5 minutes).
create or replace function penn.live_reading(p_train text)
returns table (polled_at timestamptz, next_stop text, sec_late int, eastbound boolean)
language sql stable as $f$
  select v.polled_at, v.next_stop, v.sec_late, v.eastbound from penn.vehicle_positions v
  where v.train_id = p_train and v.polled_at > now() - interval '5 minutes'
  order by v.polled_at desc limit 1
$f$;

-- On-time history per train number, stop and day type, from the position log (last 21 days).
-- For each train, day and stop: its delay on the last reading while that stop was its next stop.
create table if not exists penn.stop_ontime (
  train_no text not null, stop_id text not null, daytype text not null,
  n int not null, on_time int not null, avg_late_min numeric, updated_at timestamptz not null default now(),
  primary key (train_no, stop_id, daytype)
);
alter table penn.stop_ontime enable row level security;

create or replace function penn.refresh_stop_ontime() returns int language plpgsql as $f$
declare n int;
begin
  create temp table if not exists _obs on commit drop as
    select null::text train_no, null::text stop_id, null::text daytype, null::int sec_late limit 0;
  truncate _obs;
  insert into _obs
  with last_read as (
    select distinct on (v.train_id, (v.sched_dep at time zone 'America/New_York')::date, v.next_stop)
           v.train_id, (v.sched_dep at time zone 'America/New_York')::date as d, v.next_stop, v.sec_late
    from penn.vehicle_positions v
    where v.next_stop is not null and v.sched_dep is not null and v.sec_late is not null
      and v.sched_dep < now() - interval '15 minutes'
    order by v.train_id, (v.sched_dep at time zone 'America/New_York')::date, v.next_stop, v.polled_at desc
  ),
  train_stops as (   -- every stop the train number serves in the timetable
    select distinct t.block_id as train_no, st.stop_id, upper(s.stop_name) as uname
    from penn.gtfs_trips t join penn.gtfs_stop_times st using (trip_id) join penn.gtfs_stops s using (stop_id)
    where penn.gtfs_is_rail(t.route_id)
  )
  select lr.train_id, ts.stop_id,
         case when extract(isodow from lr.d) in (6, 7) then 'weekend' else 'weekday' end, lr.sec_late
  from last_read lr
  join train_stops ts on ts.train_no = lr.train_id
   and (ts.uname = upper(lr.next_stop)
        or ts.stop_id in (select a.stop_id from penn.stop_alias a where a.live_name = lr.next_stop));
  delete from penn.stop_ontime;
  insert into penn.stop_ontime (train_no, stop_id, daytype, n, on_time, avg_late_min)
  select train_no, stop_id, daytype, count(*), count(*) filter (where sec_late < 360),
         round(avg(greatest(sec_late, 0)) / 60.0, 1)
  from _obs group by 1, 2, 3;
  get diagnostics n = row_count;
  return n;
end $f$;

-- ---- Public feed functions for station.html (read-only) ---------------------------------------

create or replace function public.penn_stations()
returns json language sql stable security definer set search_path = penn, pg_temp as $f$
  select coalesce(json_agg(json_build_object('id', s.stop_id, 'name', initcap(s.stop_name)) order by s.stop_name), '[]'::json)
  from penn.gtfs_stops s
  where exists (select 1 from penn.gtfs_stop_times st join penn.gtfs_trips t using (trip_id)
                where st.stop_id = s.stop_id and penn.gtfs_is_rail(t.route_id));
$f$;

-- Every train leaving a station on a service date, with time to its last stop, stops left, on-time record and live status.
create or replace function public.penn_station(p_stop text, p_date date default null)
returns json language plpgsql stable security definer set search_path = penn, pg_temp as $f$
declare
  v_today date := (now() at time zone 'America/New_York')::date;
  v_date  date := coalesce(p_date, v_today);
  v_name  text;
begin
  if p_stop is null or p_stop !~ '^[0-9]{1,6}$' then return json_build_object('ok', false, 'reason', 'bad_station'); end if;
  select initcap(stop_name) into v_name from penn.gtfs_stops where stop_id = p_stop;
  if v_name is null then return json_build_object('ok', false, 'reason', 'bad_station'); end if;
  if v_date < v_today - 1 or v_date > v_today + 7 then return json_build_object('ok', false, 'reason', 'bad_date'); end if;

  return (
    with tr as (select * from penn.gtfs_trips_on(v_date)),
    me as (
      select tr.trip_id, tr.train_no, tr.route_id, tr.headsign, st.stop_sequence as seq, st.dep
      from tr join penn.gtfs_stop_times st on st.trip_id = tr.trip_id and st.stop_id = p_stop
    ),
    ends as (
      select me.trip_id,
             (select st.arr from penn.gtfs_stop_times st where st.trip_id = me.trip_id order by st.stop_sequence desc limit 1) as last_arr,
             (select st.stop_id from penn.gtfs_stop_times st where st.trip_id = me.trip_id order by st.stop_sequence desc limit 1) as last_stop,
             (select st.stop_id from penn.gtfs_stop_times st where st.trip_id = me.trip_id order by st.stop_sequence limit 1) as first_stop,
             (select count(*) from penn.gtfs_stop_times st where st.trip_id = me.trip_id and st.stop_sequence > me.seq) as stops_left
      from me
    ),
    res as (
      select me.train_no, r.long_name as line, r.short_name as line_code, '#' || coalesce(r.color, '5b6670') as color,
             penn.gtfs_ts(v_date, me.dep) as dep_at,
             initcap(ls.stop_name) as destination, initcap(fs.stop_name) as origin,
             round(extract(epoch from (penn.gtfs_ts(v_date, e.last_arr) - penn.gtfs_ts(v_date, me.dep))) / 60)::int as minutes_to_dest,
             e.stops_left::int as stops_to_dest,
             e.first_stop = p_stop as originates_here,
             dt.n as dest_n, dt.on_time as dest_on_time, dt.avg_late_min as dest_avg_late,
             hr.n as here_n, hr.on_time as here_on_time,
             lv.polled_at as live_at, lv.next_stop as live_next, lv.sec_late as live_sec_late,
             case when lv.polled_at is not null then penn.live_stop_seq(me.trip_id, lv.next_stop) end as live_seq, me.seq
      from me
      join ends e using (trip_id)
      join penn.gtfs_routes r on r.route_id = me.route_id
      join penn.gtfs_stops ls on ls.stop_id = e.last_stop
      join penn.gtfs_stops fs on fs.stop_id = e.first_stop
      left join penn.stop_ontime dt on dt.train_no = me.train_no and dt.stop_id = e.last_stop
        and dt.daytype = case when extract(isodow from v_date) in (6, 7) then 'weekend' else 'weekday' end
      left join penn.stop_ontime hr on hr.train_no = me.train_no and hr.stop_id = p_stop
        and hr.daytype = case when extract(isodow from v_date) in (6, 7) then 'weekend' else 'weekday' end
      left join lateral penn.live_reading(me.train_no) lv on v_date = v_today
      where e.stops_left > 0
    )
    select json_build_object(
      'ok', true, 'station', json_build_object('id', p_stop, 'name', v_name), 'date', v_date,
      'timetable_loaded', (select loaded_at from penn.gtfs_config where id = 1),
      'rows', coalesce(json_agg(json_build_object(
          'train', train_no, 'line', line, 'line_code', line_code, 'color', color,
          'dep', dep_at, 'destination', destination, 'origin', origin, 'originates_here', originates_here,
          'minutes_to_dest', minutes_to_dest, 'stops_to_dest', stops_to_dest,
          'on_time', case when dest_n >= 3 then json_build_object('n', dest_n, 'on_time', dest_on_time, 'avg_late_min', dest_avg_late) end,
          'on_time_here', case when here_n >= 3 then json_build_object('n', here_n, 'on_time', here_on_time) end,
          'live', case when live_at is not null then json_build_object(
              'min_late', greatest(0, round(coalesce(live_sec_late, 0) / 60.0))::int, 'next_stop', live_next, 'at', live_at,
              'passed_here', live_seq is not null and live_seq > seq) end)
        order by dep_at), '[]'::json))
    from res
  );
end $f$;

-- One train's stops on a service date, with live position and estimated times (departure-vision style).
create or replace function public.penn_train(p_train text, p_date date default null)
returns json language plpgsql stable security definer set search_path = penn, pg_temp as $f$
declare
  v_today date := (now() at time zone 'America/New_York')::date;
  v_date  date := coalesce(p_date, v_today);
  v_trip  text;
  v_route text;
  lv      record;
  v_seq   int;
  v_late  int;
begin
  select null::timestamptz as polled_at, null::text as next_stop, null::int as sec_late, null::boolean as eastbound into lv;
  if p_train is null or p_train !~ '^[A-Za-z0-9]{1,8}$' then return json_build_object('ok', false, 'reason', 'bad_train'); end if;
  if v_date < v_today - 1 or v_date > v_today + 7 then return json_build_object('ok', false, 'reason', 'bad_date'); end if;
  select t.trip_id, t.route_id into v_trip, v_route from penn.gtfs_trips_on(v_date) t where t.train_no = upper(p_train) limit 1;
  if v_trip is null then return json_build_object('ok', false, 'reason', 'not_running'); end if;
  if v_date = v_today then
    select * into lv from penn.live_reading(upper(p_train));
    if lv.polled_at is not null then v_seq := penn.live_stop_seq(v_trip, lv.next_stop); v_late := greatest(0, coalesce(lv.sec_late, 0)); end if;
  end if;
  return (
    select json_build_object(
      'ok', true, 'train', upper(p_train), 'date', v_date,
      'line', r.long_name, 'line_code', r.short_name, 'color', '#' || coalesce(r.color, '5b6670'),
      'live', case when lv.polled_at is not null then json_build_object(
          'min_late', round(v_late / 60.0)::int, 'next_stop', lv.next_stop, 'at', lv.polled_at, 'located', v_seq is not null) end,
      'stops', (select json_agg(json_build_object(
          'name', initcap(s.stop_name), 'stop_id', st.stop_id,
          'sched', penn.gtfs_ts(v_date, coalesce(st.dep, st.arr)),
          'est', case when v_seq is not null and st.stop_sequence >= v_seq
                      then penn.gtfs_ts(v_date, coalesce(st.dep, st.arr)) + make_interval(secs => v_late) end,
          'status', case when v_seq is null then 'scheduled'
                         when st.stop_sequence < v_seq then 'departed'
                         when st.stop_sequence = v_seq then 'next'
                         else 'upcoming' end,
          'on_time', (select case when o.n >= 3 then json_build_object('n', o.n, 'on_time', o.on_time) end
                      from penn.stop_ontime o where o.train_no = upper(p_train) and o.stop_id = st.stop_id
                        and o.daytype = case when extract(isodow from v_date) in (6, 7) then 'weekend' else 'weekday' end))
          order by st.stop_sequence)
        from penn.gtfs_stop_times st join penn.gtfs_stops s on s.stop_id = st.stop_id where st.trip_id = v_trip))
    from penn.gtfs_routes r where r.route_id = v_route
  );
end $f$;

grant execute on function public.penn_stations(), public.penn_station(text, date), public.penn_train(text, date) to anon, authenticated;

-- Build on-time history now, then daily; reload the timetable weekly (skips if unchanged).
select penn.refresh_stop_ontime();
select cron.schedule('penn-refresh-stop-ontime', '10 9 * * *', $$select penn.refresh_stop_ontime()$$);
select cron.schedule('penn-gtfs-weekly', '30 7 * * 1', $$select net.http_post(
  url := 'https://dolgqiphvvniypkqcsxv.supabase.co/functions/v1/penn-gtfs',
  headers := jsonb_build_object('Content-Type', 'application/json', 'x-penn-key', (select cron_key from penn.gtfs_config where id = 1)),
  body := '{}'::jsonb, timeout_milliseconds := 150000)$$);
