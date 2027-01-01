-- 2027-01-01: Station page fixes after first live test.
-- On-time ratings fall back to the other day type when the matching one has under 3 days of history
-- (holidays run weekend-numbered trains on weekdays, e.g. Jan 1). Adds the live-feed name "Philadelphia".
-- Train numbers: the timetable writes 222 of them with a leading zero ("0723"); the live feed drops it ("723").
-- Train numbers are now used without leading zeros everywhere, so those trains get live status and ratings.

insert into penn.stop_alias (live_name, stop_id) values ('Philadelphia', '1') on conflict do nothing;

create or replace function penn.gtfs_trips_on(p_date date)
returns table (trip_id text, train_no text, route_id text, headsign text)
language sql stable as $f$
  select t.trip_id, coalesce(nullif(ltrim(t.block_id, '0'), ''), t.block_id), t.route_id, t.headsign
  from penn.gtfs_trips t
  join penn.gtfs_calendar_dates c on c.service_id = t.service_id and c.date = p_date and c.exception_type = 1
  where penn.gtfs_is_rail(t.route_id)
$f$;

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
    select distinct coalesce(nullif(ltrim(t.block_id, '0'), ''), t.block_id) as train_no, st.stop_id, upper(s.stop_name) as uname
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


create or replace function public.penn_station(p_stop text, p_date date default null)
returns json language plpgsql stable security definer set search_path = penn, pg_temp as $f$
declare
  v_today date := (now() at time zone 'America/New_York')::date;
  v_date  date := coalesce(p_date, v_today);
  v_name  text;
  v_dt    text;
begin
  if p_stop is null or p_stop !~ '^[0-9]{1,6}$' then return json_build_object('ok', false, 'reason', 'bad_station'); end if;
  select initcap(stop_name) into v_name from penn.gtfs_stops where stop_id = p_stop;
  if v_name is null then return json_build_object('ok', false, 'reason', 'bad_station'); end if;
  if v_date < v_today - 1 or v_date > v_today + 7 then return json_build_object('ok', false, 'reason', 'bad_date'); end if;
  v_dt := case when extract(isodow from v_date) in (6, 7) then 'weekend' else 'weekday' end;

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
      left join lateral (select o.n, o.on_time, o.avg_late_min from penn.stop_ontime o
                         where o.train_no = me.train_no and o.stop_id = e.last_stop and o.n >= 3
                         order by (o.daytype = v_dt) desc limit 1) dt on true
      left join lateral (select o.n, o.on_time from penn.stop_ontime o
                         where o.train_no = me.train_no and o.stop_id = p_stop and o.n >= 3
                         order by (o.daytype = v_dt) desc limit 1) hr on true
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
  v_train text;
begin
  select null::timestamptz as polled_at, null::text as next_stop, null::int as sec_late, null::boolean as eastbound into lv;
  if p_train is null or p_train !~ '^[A-Za-z0-9]{1,8}$' then return json_build_object('ok', false, 'reason', 'bad_train'); end if;
  if v_date < v_today - 1 or v_date > v_today + 7 then return json_build_object('ok', false, 'reason', 'bad_date'); end if;
  v_train := coalesce(nullif(ltrim(upper(p_train), '0'), ''), upper(p_train));
  select t.trip_id, t.route_id into v_trip, v_route from penn.gtfs_trips_on(v_date) t where t.train_no = v_train limit 1;
  if v_trip is null then return json_build_object('ok', false, 'reason', 'not_running'); end if;
  if v_date = v_today then
    select * into lv from penn.live_reading(v_train);
    if lv.polled_at is not null then v_seq := penn.live_stop_seq(v_trip, lv.next_stop); v_late := greatest(0, coalesce(lv.sec_late, 0)); end if;
  end if;
  return (
    select json_build_object(
      'ok', true, 'train', v_train, 'date', v_date,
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
          'on_time', (select json_build_object('n', o.n, 'on_time', o.on_time)
                      from penn.stop_ontime o where o.train_no = v_train and o.stop_id = st.stop_id and o.n >= 3
                      order by (o.daytype = case when extract(isodow from v_date) in (6, 7) then 'weekend' else 'weekday' end) desc limit 1))
          order by st.stop_sequence)
        from penn.gtfs_stop_times st join penn.gtfs_stops s on s.stop_id = st.stop_id where st.trip_id = v_trip))
    from penn.gtfs_routes r where r.route_id = v_route
  );
end $f$;

select penn.refresh_stop_ontime() as ontime_rows;
