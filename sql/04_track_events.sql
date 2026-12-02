-- Capture what the station looked like at the moment each track was assigned or changed,
-- so displacement patterns (who got bumped where, and how late everyone was) can be studied later.

alter table penn.departures add column if not exists first_track      text;     -- track when first posted (track = latest)
alter table penn.departures add column if not exists sec_late_at_post int;      -- this train's delay when its track went up
alter table penn.departures add column if not exists posted_live      boolean;  -- true if we saw the track go up (timing exact);
                                                                                -- false if it was already up when first seen

-- Rows from before this change: their current track is the best record of the first one.
update penn.departures set first_track = track where first_track is null and track is not null;

-- One row per track assignment or change. occupancy is the whole board at that moment, compact:
--   [[train_id, track_or_null, delay_min, is_amtrak, minutes_until_sched_dep], ...]
create table if not exists penn.track_events (
  id            bigserial primary key,
  at            timestamptz not null default now(),
  service_date  date not null,
  train_id      text not null,
  is_amtrak     boolean not null default false,
  kind          text not null check (kind in ('posted', 'posted_unseen', 'changed')),
  track         text not null,
  prev_track    text,
  sec_late      int,
  minutes_to_dep int,
  occupancy     jsonb not null
);
create index if not exists track_events_train_idx on penn.track_events (train_id, service_date);
create index if not exists track_events_date_idx  on penn.track_events (service_date);
alter table penn.track_events enable row level security;

create or replace function penn.ingest(p_items jsonb)
returns int language plpgsql as $$
declare n int;
begin
  -- 1. Before updating anything, note every track that just went up or changed, with a station snapshot.
  begin
    with inc as (
      select distinct on (i->>'train_id')
             ((i->>'sched_dep')::timestamptz at time zone 'America/New_York')::date as service_date,
             i->>'train_id' as train_id, nullif(i->>'track', '') as track,
             (i->>'sched_dep')::timestamptz as sched_dep, (i->>'sec_late')::int as sec_late,
             coalesce((i->>'is_amtrak')::boolean, false) as is_amtrak
      from jsonb_array_elements(p_items) i
      where i->>'train_id' is not null and i->>'sched_dep' is not null
    ),
    snap as (
      select jsonb_agg(jsonb_build_array(train_id, track, round(coalesce(sec_late, 0) / 60.0, 1), is_amtrak,
                                         round(extract(epoch from sched_dep - now()) / 60)::int)
                       order by sched_dep) as occ
      from inc
    )
    insert into penn.track_events (service_date, train_id, is_amtrak, kind, track, prev_track, sec_late, minutes_to_dep, occupancy)
    select inc.service_date, inc.train_id, inc.is_amtrak,
           case when d.train_id is null then 'posted_unseen' when d.track is null then 'posted' else 'changed' end,
           inc.track, d.track, inc.sec_late,
           round(extract(epoch from inc.sched_dep - now()) / 60)::int,
           (select occ from snap)
    from inc
    left join penn.departures d on d.service_date = inc.service_date and d.train_id = inc.train_id
    where inc.track is not null and (d.track is null or d.track <> inc.track);
  exception when others then
    insert into penn.poll_log (ok, n, message) values (true, 0, 'track event capture skipped: ' || left(sqlerrm, 200));
  end;

  -- 2. Upsert departures (unchanged behavior, plus the at-posting fields).
  insert into penn.departures as d
    (service_date, train_id, line_code, line_name, destination, sched_dep, track,
     track_posted_at, status, sec_late, is_amtrak, first_track, sec_late_at_post, posted_live)
  select distinct on (i->>'train_id') ((i->>'sched_dep')::timestamptz at time zone 'America/New_York')::date,
         i->>'train_id', i->>'line_code', i->>'line_name', i->>'destination',
         (i->>'sched_dep')::timestamptz, nullif(i->>'track',''),
         case when nullif(i->>'track','') is not null then now() end,
         i->>'status', (i->>'sec_late')::int, coalesce((i->>'is_amtrak')::boolean,false),
         nullif(i->>'track',''),
         case when nullif(i->>'track','') is not null then (i->>'sec_late')::int end,
         case when nullif(i->>'track','') is not null then false end
  from jsonb_array_elements(p_items) i
  where i->>'train_id' is not null and i->>'sched_dep' is not null
  on conflict (service_date, train_id) do update set
    track            = coalesce(excluded.track, d.track),
    track_posted_at  = case when d.track is distinct from excluded.track and excluded.track is not null
                            then now() else d.track_posted_at end,
    first_track      = coalesce(d.first_track, excluded.track),
    sec_late_at_post = case when d.track is null and excluded.track is not null then excluded.sec_late else d.sec_late_at_post end,
    posted_live      = case when d.track is null and excluded.track is not null then true else d.posted_live end,
    status           = coalesce(excluded.status, d.status),
    sec_late         = coalesce(excluded.sec_late, d.sec_late),
    line_name        = coalesce(excluded.line_name, d.line_name),
    destination      = coalesce(excluded.destination, d.destination),
    last_seen        = now();
  get diagnostics n = row_count;
  insert into penn.poll_log (ok, n) values (true, n);

  -- 3. Log predictions (a logging problem never blocks the board).
  begin
    perform penn.log_predictions();
  exception when others then
    insert into penn.poll_log (ok, n, message) values (true, n, 'prediction log skipped: ' || left(sqlerrm, 200));
  end;
  return n;
end $$;

-- Analysis helper: each NJT track assignment next to the train's usual track as of that day,
-- whether that usual track was occupied at the moment, and by whom.
create or replace view penn.displacements as
with usual as (
  select e.id, (
    select d.track from penn.departures d
    where d.train_id = e.train_id and d.track is not null
      and d.service_date < e.service_date and d.service_date >= e.service_date - 60
    group by d.track order by count(*) desc, d.track limit 1) as usual_track
  from penn.track_events e
  where not e.is_amtrak and e.kind in ('posted', 'posted_unseen')
)
select e.service_date, e.at, e.train_id, e.track, u.usual_track,
       case when u.usual_track is null then null else e.track <> u.usual_track end as off_usual,
       round(coalesce(e.sec_late, 0) / 60.0, 1) as delay_min,
       (select jsonb_agg(jsonb_build_object('train', o->>0, 'delay_min', (o->>2)::numeric, 'amtrak', (o->>3)::boolean))
        from jsonb_array_elements(e.occupancy) o
        where o->>1 = u.usual_track and o->>0 <> e.train_id) as usual_track_held_by,
       e.minutes_to_dep, e.kind
from penn.track_events e
join usual u on u.id = e.id;
