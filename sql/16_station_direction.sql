-- 2027-01-01: Station page direction filter. penn_station rows gain key toward_nyc:
-- true = heading toward New York / Hoboken (GTFS direction_id 0 on every NJT line into NY or Hoboken),
-- false = heading away, null = Atlantic City line (never goes to New York). Nothing else changes.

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
      select tr.trip_id, tr.train_no, tr.route_id, tr.headsign, st.stop_sequence as seq, st.dep, gt.direction_id
      from tr join penn.gtfs_stop_times st on st.trip_id = tr.trip_id and st.stop_id = p_stop
      join penn.gtfs_trips gt on gt.trip_id = tr.trip_id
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
             case when r.short_name = 'ATLC' or me.direction_id is null then null else me.direction_id = 0 end as toward_nyc,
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
          'dep', dep_at, 'destination', destination, 'origin', origin, 'originates_here', originates_here, 'toward_nyc', toward_nyc,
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
